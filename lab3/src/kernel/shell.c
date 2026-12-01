#include <stdint.h>
#include <stddef.h>
#include "uart.h"
#include "shell.h"
#include "cpio.h"
#include "user.h"
#define BOOTLOADER_ADD 0x60000

char buffer[128];
static unsigned int index;

static int str_equal(char *s1, char *s2){
    while( *s1!='\0' && *s2!='\0'){
        if(*s1 != *s2){
            return 0;
        }
        s1++;
        s2++;
    }
    return (*s1=='\0'&&*s2=='\0');
}

static int str_prefix(const char *str, const char *prefix){
    while(*prefix != '\0'){
        if(*str != *prefix) {
            return 0;
        }
        str++;
        prefix++;
    }
    return 1;
}

static void reboot(void* dtb){
    void (*bootloader) (void *) = (void (*)(void *)) BOOTLOADER_ADD;
    bootloader(dtb);

    // for 保險不小心回來後繼續跑舊的 kernel
    while(1){
    }
}

static void exec(void *initramfs, const char *filename){
    char *data;
    unsigned int size;

    /* Check whether initramfs is available */
    if(initramfs == NULL){
        uart_puts("Initramfs unavailable\r\n");
        return;
    }
    /* Check filename */
    if(*filename == '\0'){
        uart_puts("Missing filename\r\n");
        return;
    }
    
    /* Find the user program using cpio_find_file() */
    if(cpio_find_file(initramfs, filename, &data ,&size)){
        /* Check file size */
        if(size == 0 || size % 4 != 0){
            uart_puts("Invalid program size\r\n");
            return;
        }        

        /* Check the entry address alignment (4 bytes) */
        if(((uintptr_t)data & 0x3) != 0){
            uart_puts("Invalid entry alignment\r\n");
            return;
        }
        /* Enter user mode */
        enter_user_mode(data);
    }
    else {
        uart_puts("file didn't exit\r\n");
    }
    return;
}

void shell_run(void *dtb, void *initramfs){
    uart_puts("# ");
    index = 0;
    int is_prev_r = 0;
    while(1){
        char c = uart_recv();
        if(c == '\n' && is_prev_r){
            is_prev_r = 0;
            continue;
        }
        if (c == '\r' || c == '\n') {
            is_prev_r = c=='\r';
            uart_puts("\n");
            buffer[index] = '\0';
            if(index == 0) {
                uart_puts("# ");
            }
            else {
                // string comepare 
                // if exit command 
                if(str_equal("help", buffer)){
                    uart_puts("help : print this help menu \nhello : Hello World!\nreboot : Rebooting to bootloader"); 
                }
                else if(str_equal("hello" ,buffer)){
                    uart_puts("Hello World!");
                }
                else if(str_equal("reboot" ,buffer)){
                    uart_puts("Rebooting to bootloader...");
                    reboot(dtb);
                }
                else if(str_prefix(buffer, "exec ")){
                    char *filename = buffer + 5; // command exec user.img 
                    exec(initramfs ,filename);   //         0123456789ABC
                }
                // not exit command
                else {
                    uart_puts("Unknown command: "); 
                    uart_puts(buffer); 
                }
                uart_puts("\n# ");
            }
            index = 0;
        }
        else {
            if(index*1ULL < sizeof(buffer)-1) {
                is_prev_r = 0;
                uart_send(c);
                buffer[index++] = c;
            }
        }
    }
}

