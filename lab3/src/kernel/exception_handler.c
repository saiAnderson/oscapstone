#include <stdint.h>
#include "uart.h"
#include "exception_handler.h"

void exception_entry(void)
{
    uint64_t spsr;
    uint64_t elr;
    uint64_t esr;

    /* Read SPSR_EL1 */
    __asm__ volatile (
        "mrs %0, SPSR_EL1":
        "=r"(spsr)
    );

    /* Read ELR_EL1 */
    __asm__ volatile (
        "mrs %0, ELR_EL1":
        "=r"(elr)
    );
    
    /* Read ESR_EL1 */
    __asm__ volatile (
        "mrs %0, ESR_EL1":
        "=r"(esr)
    );

    /* Print the three registers */
    uart_puts("Print SPSR_EL1 : ");
    uart_hex((uint32_t)spsr);
    uart_puts("\r\n");

    uart_puts("Print ELR_EL1 : ");
    uart_hex((uint32_t)elr);
    uart_puts("\r\n");

    uart_puts("Print ESR_EL1 : ");
    uart_hex((uint32_t)esr);
    uart_puts("\r\n");
}