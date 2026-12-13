/* Read only, session-bound USB transport for diagnose.rs. */
#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#ifndef FOGONA_DIAGNOSE_PRODUCT
#error A unique session product is required
#endif
static uint32_t location_id(libusb_device *dev) {
    uint8_t ports[7] = {0};
    int n = libusb_get_port_numbers(dev, ports, sizeof(ports));
    uint32_t location = (uint32_t)libusb_get_bus_number(dev) << 24;
    for (int i = 0; i < n && i < 6; i++) location |= (uint32_t)(ports[i] & 15) << (20-i*4);
    return location;
}
int main(int argc, char **argv) {
    int reboot = argc == 2 && !strcmp(argv[1], "reboot-bootloader");
    unsigned long start = 0, count = 0;
    if (!reboot) {
        if (argc != 4 || strcmp(argv[1], "read")) return 2;
        char *end;
        errno = 0;
        start = strtoul(argv[2], &end, 0);
        if (!argv[2][0] || errno || *end || start > 0xffffffffUL) return 2;
        count = strtoul(argv[3], &end, 0);
        if (!argv[3][0] || errno || *end || !count || count > 65536 || start + count > 0x100000000ULL) return 2;
        if (isatty(STDOUT_FILENO)) { fputs("Redirect binary output to a file.\n", stderr); return 2; }
    }
    const char *selected = getenv("VIOLET_DIAGNOSE_LOCATION");
    uint32_t location = 0;
    if (selected) {
        char *end;
        errno = 0;
        unsigned long parsed = strtoul(selected, &end, 0);
        if (!*selected || errno || *end || parsed > 0xffffffffUL) return 2;
        location = (uint32_t)parsed;
    }
#ifdef __APPLE__
    if (!selected) { fputs("A live diagnostic USB location is required. Use fogona_repair.py.\n", stderr); return 2; }
#endif
    libusb_context *ctx;
    if (libusb_init(&ctx)) return 1;
    libusb_device_handle *h = NULL;
    for (int attempt = 0; attempt < 300 && !h; attempt++) {
        libusb_device **list;
        ssize_t n = libusb_get_device_list(ctx, &list);
        int matches = 0;
        for (ssize_t i = 0; i < n; i++) {
            if (selected && location_id(list[i]) != location) continue;
            struct libusb_device_descriptor d;
            if (libusb_get_device_descriptor(list[i], &d) || d.idVendor != 0x1209 || d.idProduct != 1) continue;
            libusb_device_handle *candidate = NULL;
            if (libusb_open(list[i], &candidate)) continue;
            unsigned char product[128] = {0};
            const char expected[] = FOGONA_DIAGNOSE_PRODUCT;
            int size = libusb_get_string_descriptor_ascii(candidate, d.iProduct, product, sizeof(product));
            if (size == (int)sizeof(expected)-1 && !memcmp(product, expected, size)) {
                matches++;
                if (!h) h = candidate;
                else libusb_close(candidate);
            } else libusb_close(candidate);
        }
        if (n >= 0) libusb_free_device_list(list, 1);
        if (matches > 1) {
            libusb_close(h); libusb_exit(ctx);
            fputs("Ambiguous diagnostic session.\n", stderr); return 3;
        }
        if (!h) usleep(100000);
    }
    if (!h) { libusb_exit(ctx); fputs("Diagnostic session unavailable.\n", stderr); return 1; }
    int failed = 0;
    if (reboot) failed = libusb_control_transfer(h, 0x40, 0x5e, 0, 0, NULL, 0, 1000) != 0;
    else {
        unsigned char data[4096];
        for (unsigned long i = 0; i < count; i++) {
            unsigned long block = start + i;
            int got = libusb_control_transfer(h, 0xc0, 0x60, block & 65535, block >> 16, data, sizeof(data), 5000);
            if (got != (int)sizeof(data) || fwrite(data, 1, sizeof(data), stdout) != sizeof(data)) { failed = 1; break; }
        }
        if (fflush(stdout)) failed = 1;
    }
    /* macOS may hang closing a disconnected USB handle. Record completion
       before close so the host can also verify the actual Fastboot serial. */
    if (reboot && !failed) {
        puts("reboot-accepted");
        fflush(stdout);
    }
    libusb_close(h); libusb_exit(ctx);
    return failed;
}
