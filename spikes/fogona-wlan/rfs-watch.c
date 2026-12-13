/* Host USB diagnostics tool for VioletOS on Moto G Play 2024 (fogona, 1209:0001).
 * A spike's copy: an image of today answers it in full only with USB access on (Settings).
 * Build: cc -O2 fogona_host.c $(pkg-config --cflags --libs libusb-1.0) -o fogona-host
 */
#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int dump_req(libusb_device_handle *h, uint8_t req) {
    unsigned char buf[3584];
    for (uint16_t chunk = 0; chunk < 256; chunk += 14) {
        int rc = libusb_control_transfer(h, 0xc0, req, chunk, 0, buf, sizeof(buf), 1000);
        if (rc < 0) return rc;
        if (rc == 0) break;
        fwrite(buf, 1, (size_t)rc, stdout);
        if (rc < (int)sizeof(buf)) break;
    }
    fflush(stdout);
    return 0;
}

int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "status";
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) < 0) return 1;

    libusb_device_handle *h = NULL;
    for (int attempt = 0; attempt < 300 && !h; attempt++) {
        libusb_device **list = NULL;
        ssize_t n = libusb_get_device_list(ctx, &list);
        for (ssize_t i = 0; i < n; i++) {
            struct libusb_device_descriptor d;
            if (libusb_get_device_descriptor(list[i], &d) == 0 &&
                d.idVendor == 0x1209 && d.idProduct == 0x0001) {
                if (libusb_open(list[i], &h) == 0) {
                    unsigned char prod[128] = {0};
                    int nprod = libusb_get_string_descriptor_ascii(h, d.iProduct, prod, sizeof(prod));
                    const char product[] = "VioletOS Fogona";
                    if (nprod == (int)sizeof(product) - 1 && memcmp(prod, product, nprod) == 0) {
                        fprintf(stderr, "Connected: '%s' (%04x:%04x)\n", prod, d.idVendor, d.idProduct);
                        break;
                    }
                    libusb_close(h);
                    h = NULL;
                }
            }
        }
        libusb_free_device_list(list, 1);
        if (!h) usleep(100000);
    }
    if (!h) {
        fprintf(stderr, "Timed out waiting for VioletOS fogona (1209:0001)\n");
        libusb_exit(ctx);
        return 2;
    }

    int rc = 0;
    if (strcmp(cmd, "join-secret") == 0) {
        unsigned char secret[128]={0};
        if (fread(secret,1,sizeof(secret),stdin)!=sizeof(secret)) rc=LIBUSB_ERROR_IO;
        for (size_t i=0;!rc && i<sizeof(secret);i+=2) {
            uint16_t word=secret[i]|(uint16_t)secret[i+1]<<8;
            rc=libusb_control_transfer(h,0x40,0x57,(uint16_t)i,word,NULL,0,1000);
        }
        if (!rc) rc=libusb_control_transfer(h,0x40,0x58,0,0,NULL,0,1000);
        volatile unsigned char *erase=secret;
        for (size_t i=0;i<sizeof(secret);++i) erase[i]=0;
    } else if (strcmp(cmd, "join-profile") == 0 && argc==3) {
        char ssid[34]={0};
        FILE *profile=fopen(argv[2],"r");
        if (!profile || !fgets(ssid,sizeof(ssid),profile)) {
            if (profile) fclose(profile);
            rc=LIBUSB_ERROR_IO;
        } else {
            fclose(profile);
            size_t len=strcspn(ssid,"\r\n");
            if (!len || len>32) rc=LIBUSB_ERROR_INVALID_PARAM;
            for (size_t i=0;!rc && i<len;i+=2) {
                uint16_t word=(unsigned char)ssid[i];
                if (i+1<len) word|=(uint16_t)(unsigned char)ssid[i+1]<<8;
                rc=libusb_control_transfer(h,0x40,0x55,(uint16_t)i,word,NULL,0,1000);
            }
            if (!rc)
                rc=libusb_control_transfer(h,0x40,0x56,(uint16_t)len,0,NULL,0,1000);
            volatile char *erase=ssid;
            for (size_t i=0;i<sizeof(ssid);++i) erase[i]=0;
        }
    } else if (strcmp(cmd, "monitor") == 0) {
        uint16_t offset = 0;
        unsigned seen = 0;
        unsigned char data[3584];
        for (unsigned ticks = 0; ticks < 5000; ++ticks) {
            int n = libusb_control_transfer(h, 0xc0, 0x51, offset, 0, data, sizeof(data), 300);
            if (n < 0) {
                if (n == LIBUSB_ERROR_NO_DEVICE || n == LIBUSB_ERROR_NOT_FOUND) break;
            } else if ((unsigned)n > seen) {
                fwrite(data + seen, 1, (unsigned)n - seen, stdout);
                fflush(stdout);
                seen = n;
                if (seen == sizeof(data)) {
                    offset += sizeof(data) / 256;
                    seen = 0;
                }
            }
            usleep(10 * 1000);
        }
    } else if (strcmp(cmd, "status") == 0) {
        rc = dump_req(h, 0x51);
    } else if (strcmp(cmd, "log") == 0) {
        rc = dump_req(h, 0x52);
    } else if (strcmp(cmd, "all") == 0) {
        rc = dump_req(h, 0x51);
        if (rc == 0) {
            printf("\n=== Kernel/Loader Log ===\n");
            rc = dump_req(h, 0x52);
        }
    } else if (strcmp(cmd, "touch") == 0 && argc >= 5) {
        uint16_t x = (uint16_t)atoi(argv[2]);
        uint16_t y = (uint16_t)atoi(argv[3]);
        uint16_t down = (uint16_t)(atoi(argv[4]) ? 1 : 0);
        rc = libusb_control_transfer(h, 0x40, 0x54, (uint16_t)((x & 0x7fff) | (down << 15)), y, NULL, 0, 1000);
        if (rc == 0) fprintf(stderr, "Injected touch (%u, %u, down=%u)\n", x, y, down);
    } else if (strcmp(cmd, "reboot-bootloader") == 0) {
        rc = libusb_control_transfer(h, 0x40, 0x5e, 0, 0, NULL, 0, 500);
        if (rc == 0) fprintf(stderr, "Sent reboot-bootloader (0x5e)\n");
    } else if (strcmp(cmd, "reboot") == 0) {
        rc = libusb_control_transfer(h, 0x40, 0x5f, 0, 0, NULL, 0, 500);
        if (rc == 0) fprintf(stderr, "Sent reboot (0x5f)\n");
    } else {
        rc = LIBUSB_ERROR_INVALID_PARAM;
        fprintf(stderr, "Usage: %s [status|log|all|touch X Y DOWN|reboot-bootloader|reboot]\n", argv[0]);
    }

    if (rc < 0) fprintf(stderr, "%s: %s\n", cmd, libusb_error_name(rc));
    libusb_close(h);
    libusb_exit(ctx);
    return rc < 0 ? 1 : 0;
}
