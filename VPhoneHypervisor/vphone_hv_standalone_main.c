#include "vphone_hv_embed.h"
#include <string.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--sep-worker") == 0) {
            return vphone_hv_sep_worker_main(argc, argv);
        }
    }
    return vphone_hv_cli_main(argc, argv);
}
