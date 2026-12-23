// Stands in for the USB client in USBClientTests.sh. Takes the same arguments
// and, like the real one, runs until it is told to end or the server is gone,
// but attaches nothing.

#include <arpa/inet.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void detach(int signal) {
    (void)signal;
    _exit(0);
}

int main(int argc, char **argv) {
    const char *expected[] = {"--remote", "127.0.0.1", "--tcp-port", NULL, "attach", "--busid", "1-1"};
    if (argc != 8) {
        fprintf(stderr, "error: %d arguments\n", argc);
        return 2;
    }
    for (int i = 0; i < 7; i++) {
        if (expected[i] && strcmp(argv[i + 1], expected[i]) != 0) {
            fprintf(stderr, "error: unexpected argument %s\n", argv[i + 1]);
            return 2;
        }
    }
    signal(SIGTERM, detach);

    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((unsigned short)atoi(argv[4]))};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        fprintf(stderr, "error: connection refused\n");
        return 1;
    }
    char byte;
    while (read(fd, &byte, 1) > 0) {
    }
    fprintf(stderr, "error: connection lost: closed\n");
    return 1;
}
