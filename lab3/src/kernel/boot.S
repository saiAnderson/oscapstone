.section ".text.boot", "ax"

.global _start
.extern __stack_top
.extern __bss_start
.extern __bss_end
.extern kernel_main

_start:
  /*x0 is the address DTB*/
  mov x20, x0
  /*
   * 讀取目前 CPU core 的 MPIDR_EL1，
   * 將結果放入一個通用暫存器。
   */
   mrs x0, mpidr_el1 

  /*
   * 使用 bitmask，只保留 MPIDR_EL1 的 Aff0，
   * 也就是最低 8 bits，取得 core ID。
   */
  and x0, x0, #0xff

  /*
   * 如果 core ID 等於 0，
   * 跳到 primary_core。
   */
   cbz x0, primary_core

secondary_core_hang:
  /*
   * Core 1、2、3 在這裡等待。
   * 使用 wfe，醒來後再跳回 secondary_core_hang。
   */
  wfe
  b secondary_core_hang


primary_core:
  /* 設定 SCR_EL3 */
  /* AArch64 (RW[10] = 1) (RES1[5:4]=1) non secure world(NS[0]=1)*/
  mov x1, #0b10000110001
  msr SCR_EL3, x1 

  /* 設定 SPSR_EL3 (we want after eret it will go to EL2_h and use SPSR_EL2 )*/ 
  /* [DAIF] [] [M4(AArch64=0)][M3 M2 M1 M0]  */
  /* 9    6 5  4               0*/
  mov x1, #0b1111001001  
  msr SPSR_EL3, x1 

  /* 設定 ELR_EL3 */
  adr x1, el2_entry
  msr ELR_EL3, x1 

  /* Exception Return */
  eret

el2_entry:
  /* 設定 HCR_EL2 */
  // [RW] (1: AArch64 ; 0:AArch32)
  //  31
  mov x1, 0x80000000
  msr HCR_EL2, x1 

  /* 設定 SPSR_EL2 */
  mov x1, 0b1111000101
  msr SPSR_EL2, x1 

  /* 設定 ELR_EL2 */
  adr x1, el1_entry
  msr ELR_EL2, x1 

  /* Exception Return */
  eret

el1_entry:
  /* 設定 sp = __stack_top */
  ldr x12, =__stack_top
  mov sp, x12

  /* 取得 Vector Table 位址 */
  adr x1, exception_vector_table

  /* 設定 VBAR_EL1 */
  msr VBAR_EL1, x1 

  /* Instruction Synchronization */
  isb

  /* 載入 __bss_start 和 __bss_end */
  ldr x9, =__bss_start
  ldr x10, =__bss_end

clear_bss:
  /* 步驟 3：比較目前位置與結束位置 */
  cmp x9, x10
  b.hs clear_bss_done

  /* 步驟 4：一次清 16 bytes */
  stp xzr, xzr, [x9], #16

  /* 步驟 5：回到 clear_bss */
  b clear_bss

clear_bss_done:
  // move DTB address to x0
  mov x0, x20 
  /* 步驟 6：呼叫 kernel_main */
  bl kernel_main

hang:
  wfe
  b hang