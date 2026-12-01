.section ".text", "ax"

.global enter_user_mode
.extern __user_stack_top

enter_user_mode:

    /* Set SPSR_EL1 to EL0t */
    mov x1, #0x3C0
    msr SPSR_EL1, x1

    /* Set user program entry address */
    msr ELR_EL1, x0

    /* Initialize user stack */
    ldr x1, =__user_stack_top
    msr SP_EL0, x1

    /* Enter User Mode */
    eret