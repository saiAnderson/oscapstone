.section ".text", "ax"

.global exception_vector_table

.align 11
exception_vector_table:

    /* Group 1: Current EL with SP_EL0 */
    EL1t: 
         b . //sync_handler

        .align 7 
            b . //irq_handler

        .align 7
            b . //fiq_handler

        .align 7
            b . //serror_handler


    /* Group 2: Current EL with SP_ELx */
    .align 7
    EL1h: 
            b . //sync_handler
         
        .align 7 
            b . //irq_handler

        .align 7
            b . //fiq_handler

        .align 7
            b . //serror_handler


    /* Group 3: Lower EL with AArch64 */
    .align 7 
    Lower_EL_AArch64:
            b . //sync_handler
         
        .align 7 
            b . //irq_handler

        .align 7
            b . //fiq_handler

        .align 7
            b . //serror_handler


    /* Group 4: Lower EL with AArch32 */
    .align 7 
    Lower_EL_AArch32:
            b . //sync_handler
         
        .align 7 
            b . //irq_handler

        .align 7
            b . //fiq_handler

        .align 7
            b . //serror_handler

    /* Padding (整張 Table 必須保留完整的 2048 bytes 空間) */
    .align 11
exception_vector_table_end: