// Dual-mode ESP32 controller. UART0 is wired to the board's USB bridge.
// RTS and DTR are reset/boot signals, so use buffered I/O without flow control.
#include "driver/uart.h"
#include "esp_bt.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

enum { port = UART_NUM_0, command = 1, acl = 2, max_acl_payload = 1024 };

static void can_send(void) {}

static int from_controller(uint8_t *packet, uint16_t length)
{
    // VHCI supplies the H4 indicator. Keep whole events and ACL packets together.
    return uart_write_bytes(port, packet, length) == length ? 0 : -1;
}

static const esp_vhci_host_callback_t callbacks = {
    .notify_host_send_available = can_send,
    .notify_host_recv = from_controller,
};

static bool read_body(uint8_t *destination, size_t length)
{
    return !length || uart_read_bytes(port, destination, length, pdMS_TO_TICKS(250)) == length;
}

void app_main(void)
{
    const uart_config_t serial = {
        .baud_rate = 921600,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    ESP_ERROR_CHECK(uart_param_config(port, &serial));
    ESP_ERROR_CHECK(uart_set_pin(port, 1, 3, UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE));
    ESP_ERROR_CHECK(uart_driver_install(port, 16384, 16384, 0, NULL, 0));

    esp_bt_controller_config_t config = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_bt_controller_init(&config));
    ESP_ERROR_CHECK(esp_bt_controller_enable(ESP_BT_MODE_BTDM));
    ESP_ERROR_CHECK(esp_vhci_host_register_callback(&callbacks));

    // The guest sends only commands and ACL. Never pass truncated data to VHCI.
    static uint8_t packet[5 + max_acl_payload];
    for (;;) {
        if (uart_read_bytes(port, packet, 1, portMAX_DELAY) != 1) continue;
        if (packet[0] != command && packet[0] != acl) continue;
        size_t header = packet[0] == command ? 4 : 5;
        if (!read_body(packet + 1, header - 1)) continue;
        size_t length = packet[3];
        if (packet[0] == acl) length |= (size_t)packet[4] << 8;
        if (length > max_acl_payload) {
            uart_flush_input(port);
            continue;
        }
        if (!read_body(packet + header, length)) continue;

        // Host Buffer Size (0x0c33). The ESP32 rejects a zero SCO length or
        // count with status 0x12, even with no synchronous links configured.
        // Supply the minimum for these unused fields. Keep ACL credits intact.
        if (packet[0] == command && packet[1] == 0x33 && packet[2] == 0x0c && length == 7) {
            if (!packet[6]) packet[6] = 1;
            if (!packet[9] && !packet[10]) packet[9] = 1;
        }
        while (!esp_vhci_host_check_send_available()) vTaskDelay(1);
        esp_vhci_host_send_packet(packet, header + length);
    }
}
