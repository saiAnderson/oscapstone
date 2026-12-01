# Basic Exercise 1 - Exception (30%)

## 目標

本次 Exercise 在 Lab 1 的 UART、Shell、Mailbox，以及 Lab 2 的 UART Bootloader、DTB、Initramfs / CPIO 基礎上，實作 AArch64 Exception Handling，讓 Kernel 能在 EL1 執行，並透過 Shell 啟動 EL0 的 User Program。

- 初始化 Exception Level：EL3 → EL2 → EL1（本專案的 QEMU 開機路徑）。
- 建立 Exception Vector Table，設定 `VBAR_EL1`。
- 實作 Synchronous Exception Handler，讀取 SPSR_EL1、ELR_EL1、ESR_EL1。
- 保存與恢復 General-purpose Registers（GPR）。
- 配置獨立的 User Stack，透過 `eret` 進入 EL0。
- 編譯獨立 User Program，打包進 Initramfs，實作 Shell `exec` 指令。
- 驗證 User Program 連續五次執行 SVC，並正確返回 EL0。

實作環境：WSL Ubuntu、AArch64 GNU Cross Toolchain、QEMU `raspi3b`、GDB Multiarch。此 Exercise 聚焦同步例外，不包含 Timer IRQ、UART IRQ、MMU 或完整 Process Management。

課程：[OSC2025 Lab 3 — Basic Exercise 1](https://nycu-caslab.github.io/OSC2025/labs/lab3.html#basic-exercise-1-exception-30)；專案：[oscapstone/lab3](https://github.com/saiAnderson/oscapstone/tree/main/lab3)。

## 1. 整體架構

```mermaid
flowchart TD
    A[QEMU: 載入 Bootloader 與 Initramfs] --> B[UART Bootloader: 接收 Kernel]
    B --> C[boot.S: EL3 → EL2 → EL1]
    C --> D[初始化 Kernel Stack、VBAR_EL1、BSS]
    D --> E[kernel_main: UART、DTB、CPIO、Mailbox]
    E --> F[Shell: exec user.img]
    F --> G[cpio_find_file: 取得 Binary 位址與大小]
    G --> H[user_mode.S: 設定 SPSR、ELR、SP_EL0]
    H -->|eret| I[EL0: User Program]
    I -->|svc #0| J[EL1: Vector Table + 0x400]
    J --> K[save_all → exception_entry → load_all]
    K -->|eret| I
    I -->|計數達到 5| L[EL0: hang 無窮迴圈]
```

核心概念：把程式載入 RAM 與讓 CPU 開始執行程式是兩件不同的事。Initramfs 在 QEMU 啟動時已經載入 RAM，但是 `user.img` 直到 Shell 執行 `exec` 才會被 CPU 當成指令執行。

## 2. 專案檔案結構

以下僅列出本次 Exercise 相關檔案（非完整目錄）：

```text
lab3/
├── Makefile
├── linker/
│   └── kernel.ld
├── include/
│   ├── exception_handler.h
│   ├── user.h
│   ├── shell.h
│   └── cpio.h
├── src/kernel/
│   ├── boot.S
│   ├── exception.S
│   ├── exception_handler.c
│   ├── user_mode.S
│   ├── kernel.c
│   ├── shell.c
│   └── cpio.c
├── user/
│   └── program.S
├── initramfs.cpio
└── build/                      # 編譯產物
    ├── kernel/
    │   ├── kernel8.elf
    │   ├── kernel8.img
    │   └── user_mode.o
    └── user/
        ├── program.o
        ├── user.elf
        └── user.img
```

`src/kernel/user_mode.S` 原本命名為 `user.S`，後來改名以區分 Kernel 的權限切換程式與 `user/program.S` 這個真正的使用者程式。改名只影響 Makefile 的 Object 與 Source 依賴，不影響 `enter_user_mode` Symbol。

## 3. Exception Level 與 System Registers

### 3.1 Exception Level

| Exception Level | 一般用途 |
|---|---|
| EL0 | User Application，非特權執行 |
| EL1 | Operating System Kernel |
| EL2 | Hypervisor |
| EL3 | Secure Monitor |

本專案在目前 QEMU 開機路徑中由 EL3 開始初始化，依序降至 EL2、EL1。課程的 EL2 → EL1 要求則對應其中第二次切換；不代表所有 Raspberry Pi 或 QEMU 啟動方式都從 EL3 開始。

EL0 無法直接操作多數 Kernel System Registers，因此需要透過 Exception 機制請求 Kernel 服務。此處只建立權限切換，尚未啟用 MMU，不能將不同 EL 等同於已完成記憶體隔離。

### 3.2 相關 System Registers

| Register | 功能 |
|---|---|
| `CurrentEL` | 查詢目前 Exception Level，EL 位於 bits [3:2] |
| `SCR_EL3` | 控制 EL3 以下的安全狀態及執行狀態 |
| `HCR_EL2` | Hypervisor 設定；RW bit 控制 EL1 執行狀態 |
| `SPSR_ELx` | 保存 Exception 發生前的 PSTATE，或指定 ERET 後的 PSTATE |
| `ELR_ELx` | Exception Return Address |
| `ESR_ELx` | Exception Syndrome，記錄例外種類及相關資訊 |
| `VBAR_EL1` | EL1 Exception Vector Table 基底位址 |
| `SP_EL0` | EL0 使用的 Stack Pointer |
| `SP_EL1` | EL1h 使用的 Stack Pointer |

`mrs` 用於讀取 System Register，`msr` 用於寫入 System Register。一般的 `ret` 只做函式返回，而 `eret` 同時根據 ELR 與 SPSR 恢復 PC、PSTATE 和 Exception Level。

### 3.3 SPSR 的 Mode 與 DAIF

AArch64 的 Mode 欄位位於 bits [4:0]。DAIF 位於 bits [9:6]，分別為 Debug、SError、IRQ、FIQ 遮罩。

| SPSR 設定 | DAIF | M[4:0] | ERET 後狀態 |
|---|---|---|---|
| `0x3C9` | `1111` | `01001` | EL2h，SP_EL2 |
| `0x3C5` | `1111` | `00101` | EL1h，SP_EL1 |
| `0x3C0` | `1111` | `00000` | EL0t，SP_EL0 |

`t` 模式使用 SP_EL0，`h` 模式使用目前 EL 對應的 SP_ELx。DAIF 遮罩不會阻止本次使用的 SVC 同步例外。NZCV 位於 bits [31:28]，會隨算術或比較指令改變，因此執行中讀到的 SPSR 不一定與初始設定完全相同。

## 4. boot.S：EL3 → EL2 → EL1

### 4.1 降低 Exception Level

本專案保留開機時的 DTB 位址，讓 Core 0 負責初始化，其他 Core 進入等待迴圈。以下擷取主要切換程式碼：

```asm
primary_core:
    mov x1, #0x431
    msr SCR_EL3, x1

    mov x1, #0x3C9
    msr SPSR_EL3, x1

    adr x1, el2_entry
    msr ELR_EL3, x1
    eret

el2_entry:
    mov x1, #0x80000000
    msr HCR_EL2, x1

    mov x1, #0x3C5
    msr SPSR_EL2, x1

    adr x1, el1_entry
    msr ELR_EL2, x1
    eret
```

- `SCR_EL3` 的 RW bit 設定下一層執行 AArch64，NS bit 選擇 Non-secure 狀態；此設定是本專案的開機假設。
- `HCR_EL2.RW`（bit 31）指定 EL1 使用 AArch64。
- `SPSR_ELx` 指定目標 EL 與 Stack 模式。
- `ELR_ELx` 指向下一階段的 Entry Label。
- 此處沒有先發生對應的 Exception，而是主動準備 ERET 所需狀態，利用相同的硬體返回機制降低權限。

### 4.2 初始化 Kernel Stack、VBAR、BSS

```asm
el1_entry:
    ldr x12, =__stack_top
    mov sp, x12

    adr x1, exception_vector_table
    msr VBAR_EL1, x1
    isb

    ldr x9, =__bss_start
    ldr x10, =__bss_end

clear_bss:
    cmp x9, x10
    b.hs clear_bss_done
    stp xzr, xzr, [x9], #16
    b clear_bss

clear_bss_done:
    mov x0, x20
    bl kernel_main
```

`x20` 保存原先傳入的 DTB 位址。`ISB` 是 Instruction Synchronization Barrier，讓後續指令在更新後的系統狀態下執行，並非資料或指令快取清除指令。

`adr` 產生 PC-relative 位址，適合距離夠近的 Label；`ldr x1, =symbol` 是 Assembler Pseudo-instruction，可透過 Literal Pool 等方式取得 Symbol 位址。這兩種方式都能在適當條件下取得 Label 位址，但不是從該 Label 的記憶體讀取內容。

## 5. Exception Vector Table

### 5.1 CPU 如何找到 Handler？

當 CPU 接受目標為 EL1 的 Exception 時，硬體會保存原本的 PSTATE 與返回位址，設定 Exception Mask；對於同步例外，還會記錄 ESR_EL1。接著依照例外來源、執行狀態與種類，跳至 `VBAR_EL1 + offset`。

Vector Table 是指令入口區域，而不是一張存放 Function Pointer 的陣列。

### 5.2 Vector Table 格式

| 來源 | Synchronous | IRQ | FIQ | SError |
|---|---:|---:|---:|---:|
| Current EL，SP_EL0 | 0x000 | 0x080 | 0x100 | 0x180 |
| Current EL，SP_ELx | **0x200** | 0x280 | 0x300 | 0x380 |
| Lower EL，AArch64 | **0x400** | 0x480 | 0x500 | 0x580 |
| Lower EL，AArch32 | 0x600 | 0x680 | 0x700 | 0x780 |

- 共 16 個 Entry，每個 Entry 128 bytes（0x80）。
- 整張表格大小為 2048 bytes（0x800），基底位址必須符合 2 KiB Alignment。
- 本次只連接 EL1h 與 Lower EL AArch64 的 Synchronous Entry，其他入口以 `b .` 暫時停住。

### 5.3 exception.S

以下是本專案 Vector Table 的等效精簡表示（省略重複註解）：

```asm
.section ".text", "ax"
.global exception_vector_table
.extern exception_entry

.align 11
exception_vector_table:
EL1t:
    b .
    .align 7
    b .
    .align 7
    b .
    .align 7
    b .

    .align 7
EL1h:
    b exception_handler
    .align 7
    b .
    .align 7
    b .
    .align 7
    b .

    .align 7
Lower_EL_AArch64:
    b exception_handler
    .align 7
    b .
    .align 7
    b .
    .align 7
    b .

    .align 7
Lower_EL_AArch32:
    b .
    .align 7
    b .
    .align 7
    b .
    .align 7
    b .

    .align 11
exception_vector_table_end:
```

GNU AArch64 Assembler 的 `.align 11` 表示 2^11 bytes 對齊，`.align 7` 表示 2^7 bytes 對齊。使用 `b exception_handler` 而非 `bl`，避免在保存 Context 前覆寫原本的 x30（Link Register）。

早期 GDB 與 nm 驗證中，Vector Table 基底為 `0x81800`，EL1h 入口為 `0x81A00`，Lower EL AArch64 入口為 `0x81C00`，結束於 `0x82000`。這些是當時的位址，後續編譯可能變動，Offset 才是架構固定值。

## 6. Context Saving / Restoration

### 6.1 為什麼要手動保存 GPR？

CPU 進入 Exception 時，會自動保存 PSTATE、Return Address 等例外相關狀態，但不會把 x0～x30 自動推入 Stack。User Program 與 Kernel Handler 共用 GPR，C Function 呼叫及 UART 輸出都可能修改這些 Register。

例如 `user.img` 以 x0 作為迴圈計數器。如果 Handler 修改 x0 卻沒有恢復，返回 EL0 後程式行為可能錯誤。

### 6.2 Exception Frame

本實作使用 256 bytes 的 Stack Frame：31 個 64-bit GPR 共 248 bytes，加 8 bytes Padding，維持 AArch64 ABI 的 16-byte Stack Alignment。

| 相對新 SP 的 Offset | 內容 |
|---|---|
| 0x00 / 0x08 | x0 / x1 |
| 0x10 / 0x18 | x2 / x3 |
| ... | ... |
| 0xE0 / 0xE8 | x28 / x29 |
| 0xF0 | x30 |
| 0xF8 | Padding（未使用，不保證為零） |

保存時 `SP = old_SP - 0x100`，恢復後 `SP = old_SP`。當 EL0 SVC 進入 EL1 時，Handler 使用 Kernel Stack，而非 User Stack。

### 6.3 Assembly Macro

```asm
.macro save_all
    sub sp, sp, 32 * 8
    stp x0, x1, [sp, 16 * 0]
    stp x2, x3, [sp, 16 * 1]
    stp x4, x5, [sp, 16 * 2]
    stp x6, x7, [sp, 16 * 3]
    stp x8, x9, [sp, 16 * 4]
    stp x10, x11, [sp, 16 * 5]
    stp x12, x13, [sp, 16 * 6]
    stp x14, x15, [sp, 16 * 7]
    stp x16, x17, [sp, 16 * 8]
    stp x18, x19, [sp, 16 * 9]
    stp x20, x21, [sp, 16 * 10]
    stp x22, x23, [sp, 16 * 11]
    stp x24, x25, [sp, 16 * 12]
    stp x26, x27, [sp, 16 * 13]
    stp x28, x29, [sp, 16 * 14]
    str x30, [sp, 16 * 15]
.endm

.macro load_all
    ldp x0, x1, [sp, 16 * 0]
    ldp x2, x3, [sp, 16 * 1]
    ldp x4, x5, [sp, 16 * 2]
    ldp x6, x7, [sp, 16 * 3]
    ldp x8, x9, [sp, 16 * 4]
    ldp x10, x11, [sp, 16 * 5]
    ldp x12, x13, [sp, 16 * 6]
    ldp x14, x15, [sp, 16 * 7]
    ldp x16, x17, [sp, 16 * 8]
    ldp x18, x19, [sp, 16 * 9]
    ldp x20, x21, [sp, 16 * 10]
    ldp x22, x23, [sp, 16 * 11]
    ldp x24, x25, [sp, 16 * 12]
    ldp x26, x27, [sp, 16 * 13]
    ldp x28, x29, [sp, 16 * 14]
    ldr x30, [sp, 16 * 15]
    add sp, sp, 32 * 8
.endm

exception_handler:
    save_all
    bl exception_entry
    load_all
    eret
```

`stp` / `ldp` 一次存取兩個 Register；`str` / `ldr` 存取單一 Register。`bl exception_entry` 會修改 x30，但原本的 x30 已經先保存；C Handler 以 `ret` 回到 Assembly Handler，最後由 Assembly 的 `eret` 返回原本被中斷的執行流程。

目前的 Frame 只有 GPR，並非包含 FP/SIMD、所有 System Registers 的完整 Trap Frame。SPSR_EL1、ELR_EL1 仍依賴硬體暫存器，未支援 Nested Exception。

## 7. C Exception Handler

`exception_handler.c` 負責讀取與印出 Exception 資訊。這裡使用 GCC Extended Inline Assembly 的 `"=r"` Output Constraint，讓編譯器選擇 GPR 接收 `mrs` 的結果。

```c
#include <stdint.h>
#include "uart.h"
#include "exception_handler.h"

void exception_entry(void)
{
    uint64_t spsr, elr, esr;

    __asm__ volatile ("mrs %0, SPSR_EL1" : "=r"(spsr));
    __asm__ volatile ("mrs %0, ELR_EL1"  : "=r"(elr));
    __asm__ volatile ("mrs %0, ESR_EL1"  : "=r"(esr));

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
```

`include/exception_handler.h` 宣告 `void exception_entry(void);`，Makefile 則將 `exception_handler.c` 編譯成 `exception_handler.o`，與 `exception.S` 產生的 `exception.o` 分開，避免 Object File 同名。

目前 UART Hex 函式只支援 32-bit，故輸出的是 System Register 的低 32 bits。對本次測試位址足夠，但不是完整 64-bit Register Dump。

### 7.1 先驗證 EL1 → EL1

在 `kernel_main()` 的 UART 初始化之後加入：

```c
uart_puts("Before exception\n");
__asm__ volatile ("svc #0");
uart_puts("After exception\n");
```

實際 UART 輸出：

```text
Before exception
Print SPSR_EL1 : 0x600003C5
Print ELR_EL1 : 0x000803D8
Print ESR_EL1 : 0x56000000
After exception
```

- `SPSR_EL1 & 0x1F = 0x5`：Exception 來源是 EL1h；NZCV = 0110。
- `ELR_EL1 = 0x803D8`：SVC 之後的指令位址（當時 SVC 位於 0x803D4）。
- `ESR_EL1 = 0x56000000`：EC[31:26] = 0x15（AArch64 SVC）、IL[25] = 1（32-bit 指令）、ISS[15:0] = 0（SVC immediate）。
- `After exception` 成功印出：Handler 已經返回原本 Kernel 執行流程。

對 SVC 而言，ELR 已經指向下一條指令，因此不需要手動加 4；其他 Exception 種類的返回位址語意可能不同。

曾經遇到印出兩組 Register 的情況：第一組全為 0，第二組才是 SVC 的資訊。問題排查方向為避免在 SVC 前直接呼叫 `exception_entry()`。後續 UART 已只印出正確的一組。此現象的原始修改差異未完整保留，不能單靠輸出證明第一次呼叫的確切來源。

## 8. 配置 User Stack

原本的 Kernel Stack 為 16 KiB，為了讓 User Program 與 Kernel 分別使用不同 Stack，在 `linker/kernel.ld` 中新增 `.user_stack` Section：

```ld
. = ALIGN(16);
.stack (NOLOAD) : {
    __stack_bottom = .;
    . += 16K;
    __stack_top = .;
}

. = ALIGN(16);
.user_stack (NOLOAD) : {
    __user_stack_bottom = .;
    . += 16K;
    __user_stack_top = .;
}

__kernel_end = .;
```

`NOLOAD` 代表此 Section 保留執行時記憶體空間，而不必將整塊 Stack 資料放進 Raw Kernel Image。Stack 從高位址往低位址成長，初始化時需要使用 `__stack_top` 或 `__user_stack_top`，而不是 bottom。User Stack 大小 16 KiB 是本專案的靜態配置選擇，並非課程指定大小。

### 驗證 Linker Symbol

```bash
aarch64-linux-gnu-nm -n build/kernel/kernel8.elf | \
    grep -E 'enter_user_mode|__stack_|__user_stack_|__kernel_end'
```

本次實際回報：

```text
0000000000082120 T enter_user_mode
00000000000869a0 B __user_stack_bottom
000000000008a9a0 B __user_stack_top
```

User Stack 大小為 `0x8A9A0 - 0x869A0 = 0x4000 = 16 KiB`，兩端都符合 16-byte Alignment。此 Symbol 檢查證明配置與連結成功；後續 EL0 測試另外驗證權限切換。由於測試程式未實際使用 Stack，若要確認 SP_EL0 的執行時值，仍需 GDB 檢查。

## 9. user_mode.S：EL1 → EL0

此檔案本身屬於 Kernel，不是 User Program。它提供 C 可呼叫的 Assembly Function，負責準備 CPU 狀態並跳轉至指定入口。

`include/user.h`：

```c
#ifndef USER_H
#define USER_H

void enter_user_mode(const void *entry);

#endif
```

`src/kernel/user_mode.S`：

```asm
.section ".text", "ax"
.global enter_user_mode
.extern __user_stack_top

enter_user_mode:
    mov x1, #0x3C0
    msr SPSR_EL1, x1

    msr ELR_EL1, x0

    ldr x1, =__user_stack_top
    msr SP_EL0, x1

    eret
```

依 AAPCS64，C 呼叫 `enter_user_mode(data)` 時第一個 Pointer 參數放在 x0，故可直接寫入 ELR_EL1，不必再以 `adr` 找 User Program 的 Label。此函式在執行 `eret` 前仍處於 EL1，之後 CPU 才進入 EL0、使用 SP_EL0 並將 PC 設成 `data`。

注意：`eret` 不會自動返回 Shell 呼叫點。當 User Program 執行 SVC 時，硬體會重新設定 ELR_EL1，使其指向 User Program 的返回位址；該返回位址不是 Shell 的位址。

## 10. 建立獨立 User Program

`user/program.S` 是真正執行於 EL0 的程式：

```asm
.section ".text", "ax"
.global _start

_start:
    mov x0, #0

loop:
    add x0, x0, #1
    svc #0
    cmp x0, #5
    b.lt loop

hang:
    b hang
```

這個程式以 x0 作為計數器，分別在 x0 為 1、2、3、4、5 時透過 SVC 進入 Kernel。每次 Exception 處理後回到 `cmp`，直到 x0 等於 5，最後留在 `hang`。

此設計是位置無關的簡單指令序列，不含需要固定位置的絕對位址或外部資料，也沒有 `.data` / `.bss` 初始化需求，所以可由 `.text` 提取 Raw Binary 並在合適的記憶體位置直接執行。

### 10.1 Makefile：Kernel 與 User Program 分開建置

在 Kernel Object 清單加入 `$(KERNEL_BUILD_DIR)/user_mode.o`（並保留既有的 `exception.o`、`exception_handler.o`），新增以下規則：

```makefile
# Kernel: user_mode.S -> user_mode.o
$(KERNEL_BUILD_DIR)/user_mode.o: $(KERNEL_SRC_DIR)/user_mode.S | $(KERNEL_BUILD_DIR)
	$(CC) $(ASFLAGS) -c $< -o $@
```

獨立 User Program 使用另外一組規則：

```makefile
USER_BUILD_DIR := $(BUILD_DIR)/user
USER_OBJ := $(USER_BUILD_DIR)/program.o
USER_ELF := $(USER_BUILD_DIR)/user.elf
USER_IMG := $(USER_BUILD_DIR)/user.img

.PHONY: user-program

user-program: $(USER_IMG)

$(USER_OBJ): user/program.S
	mkdir -p $(USER_BUILD_DIR)
	$(CC) $(ASFLAGS) -c $< -o $@

$(USER_ELF): $(USER_OBJ)
	$(LD) -e _start -o $@ $<

$(USER_IMG): $(USER_ELF)
	$(OBJCOPY) -O binary -j .text $< $@
```

Makefile recipe 必須使用 Tab 縮排。此 Target 不會把 User Program 連結進 Kernel，也不會自動更新 CPIO。

```bash
make user-program
aarch64-linux-gnu-objdump -d build/user/user.elf
wc -c build/user/user.img
```

預期產生 `program.o`、`user.elf`、`user.img`；六條 AArch64 指令預期共 24 bytes。此大小可用上面的命令驗證，本次紀錄未保留 `wc` 實際輸出。

## 11. 將 User Program 加入 Initramfs

### 11.1 打包方式

`program.S` 是原始碼，`program.o` 是 Object File，`user.elf` 含 ELF 格式資訊，而 `user.img` 才是本次 Loader 能直接執行的 Machine Code。

在 `lab3` 下執行：

```bash
cpio -it < initramfs.cpio
cp initramfs.cpio build/initramfs.cpio.bak

# 只在 archive 尚未有 user.img 時追加一次
(
    cd build/user
    printf '%s\n' user.img | cpio -o -H newc -A -F ../../initramfs.cpio
)

cpio -it < initramfs.cpio
```

本次實際打包結果：

```text
.
hello.txt
test.txt
user.img
2 blocks
```

若重新編譯 User Program，不要一直 Append 同名檔案。`cpio_find_file()` 找到第一個匹配名稱就會返回，可能仍執行舊 Binary。建議先解包原 archive 到新的暫存目錄、覆蓋 `user.img`、重新以 `newc` 打包，再確認檔案名稱；保留原 archive 備份。

### 11.2 QEMU 如何載入 Initramfs？

沿用 Lab 2 的設定：

```makefile
INITRAMFS      := initramfs.cpio
INITRAMFS_ADDR := 0x08000000
```

QEMU 使用：

```text
-device loader,file=$(INITRAMFS),addr=$(INITRAMFS_ADDR),force-raw=on
```

Makefile 根據 archive 大小更新 DTB `/chosen` 的 `linux,initrd-start` 與 `linux,initrd-end`。因此 Kernel 可以透過 DTB 得知 Initramfs 起始與結束位址。

記憶體配置（示意，非等比例）：

```text
低位址
0x00060000  Bootloader
0x00080000  Kernel .text / .rodata / .data / .bss
            Kernel Stack (16 KiB)
            User Stack   (16 KiB)
            ...
0x08000000  Initramfs CPIO archive
            ├── hello.txt
            ├── test.txt
            └── user.img (Machine Code)
高位址
```

這裡的 User Stack 與 User Program 是兩個不同區域：Stack 在 Kernel Linker Script 靜態保留，程式碼則位於 Initramfs 內部。

## 12. Shell exec Command

### 12.1 將 Initramfs 位址傳遞給 Shell

在 `kernel_main()` 中已經有 `ramdisk_info.start` 和 `ramdisk_info.end`。原本 `shell_run(dtb)` 只知道 DTB 位址，因此本次新增 Initramfs 參數：

```c
/* include/shell.h */
void shell_run(void *dtb, void *initramfs);

/* src/kernel/kernel.c */
shell_run(dtb, (void *)(uintptr_t)ramdisk_info.start);
```

`ramdisk_info.start` 是整數型別，轉成 `void *` 後才是 CPIO 介面所需的位址。在目前 AArch64 LP64 環境中，直接 `(void *)ramdisk_info.start` 亦可；先轉 `uintptr_t` 是明確表達 Pointer-sized Integer 的用途，不會自動檢查位址是否合法。

`dtb` 參數仍保留給既有 `reboot()` 使用。這個介面避免在 Shell 重新解析 DTB，也不需新增全域 Initramfs Pointer。

目前 repository 的 `shell_run` 呼叫直接傳入 start；若 DTB 回報無效區間但 start 非零，仍可能傳入無效 archive。後續可在 `found && end > start` 成立時才傳入 start，否則傳入 `NULL`。這是建議的防禦性改善，尚非目前實作。

### 12.2 Prefix Comparison

既有 `str_equal()` 用於完整字串比對，但 `exec` 有檔名參數，因此增加 `str_prefix()`：

```c
static int str_prefix(const char *str, const char *prefix){
    while(*prefix != '\0'){
        if(*str != *prefix){
            return 0;
        }
        str++;
        prefix++;
    }
    return 1;
}
```

在 Shell 的指令分支中加入：

```c
else if(str_prefix(buffer, "exec ")){
    char *filename = buffer + 5;
    exec(initramfs, filename);
}
```

`buffer` 的內容：

```text
Index:  0 1 2 3 4 5 6 7 8 9 10 11 12 13
Value:  e x e c _ u s e r .  i  m  g \0
        ^         ^
        buffer    filename = buffer + 5
```

Index 4 的 `_` 代表空格。由於 Shell 已在輸入結尾加入 `\0`，直接使用 `buffer + 5` 就可得到完整檔名，不需配置或複製字串。

開發時曾有兩個問題：

- 原先的 `while (*prefix != ' ')` 漏掉最後的空格，可能將 `execution`、`exec123` 或單獨的 `exec` 誤判成合法指令。修正為比對至 `\0`。
- 原先宣告 `char *filename;` 後直接以索引寫入，沒有配置記憶體，也沒有補 NUL。改用 `buffer + 5`，避免未定義行為與不必要的字串複製。

### 12.3 使用既有 CPIO File Lookup

```c
int cpio_find_file(
    void *archive_start,
    const char *target,
    char **data,
    unsigned int *size
);
```

`cpio_find_file()` 解析 `newc` Header，讀取 `c_namesize` 與 `c_filesize`，將檔名區域結束位址以 `align4()` 對齊，找到真正的 File Data。匹配檔名時，透過 `*data` 回傳內容起始位址、`*size` 回傳檔案大小，並返回 1；找不到則返回 0。

`data` 指向 Machine Code，而不是 CPIO Header 或檔名。因為 archive 已經在 RAM，且本次程式位置無關，所以不必另外複製程式。但這不等於支援通用 ELF Loader。

### 12.4 exec() 實作

以下依目前 repository 實作整理，保留現有行為與錯誤訊息：

```c
#include <stdint.h>
#include <stddef.h>
#include "uart.h"
#include "cpio.h"
#include "user.h"

static void exec(void *initramfs, const char *filename){
    char *data;
    unsigned int size;

    if(initramfs == NULL){
        uart_puts("Initramfs unavailable\r\n");
        return;
    }
    if(*filename == '\0'){
        uart_puts("Missing filename\r\n");
        return;
    }

    if(cpio_find_file(initramfs, filename, &data, &size)){
        if(size == 0 || size % 4 != 0){
            uart_puts("Invalid program size\r\n");
            return;
        }
        if(((uintptr_t)data & 0x3) != 0){
            uart_puts("Invalid entry alignment\r\n");
            return;
        }
        enter_user_mode(data);
    }
    else {
        uart_puts("file didn't exit\r\n");
    }
    return;
}
```

- `initramfs` 本來就是 `void *`，呼叫 `cpio_find_file()` 時不需要轉成 `uintptr_t`。
- AArch64 每條指令為 4 bytes，PC 必須 4-byte aligned。`(uintptr_t)data & 0x3` 檢查位址最低兩個 bits 是否為零。`newc` 資料通常已符合對齊要求，此檢查是防禦性驗證。
- `size % 4` 檢查適用於本次純指令 Raw Binary，並不能驗證檔案是否真的為合法 Machine Code。
- 透過 `enter_user_mode(data)` 讓 Assembly 設定 PC 與 EL，不需要在 Shell 再寫 Inline Assembly。

## 13. 執行與測試

### 13.1 QEMU 正常執行

以下指令都以 `lab3` 為工作目錄起點，延續 Lab 2 UART Bootloader 的流程。若 User Program 已經打包，`make` 即可重建 Kernel；若需要重建 User Program，另外執行 `make user-program` 並更新 archive。

Terminal 1：

```bash
make
make run
```

Terminal 2：

```bash
cd tools
python3 send_kernel.py
cd ..
make run-socat
```

`send_kernel.py` 使用相對路徑尋找 Kernel Image，因此從 `tools` 執行。傳輸期間不要同時開啟 `socat` 讀寫同一 UART PTY。

建議先測試一般 Shell 及錯誤分支，最後才執行有效 User Program：

| 指令 | 預期結果 |
|---|---|
| `hello` | Hello World! |
| `execution` | Unknown command |
| `exec123` | Unknown command |
| `exec` | Unknown command（沒有尾端空格） |
| `exec ` | Missing filename |
| `exec abc.img` | file didn't exit（目前訊息） |
| `exec user.img` | 連續五次 SVC，之後留在 EL0 |

上表為回歸測試建議，不代表所有錯誤分支均已逐項實測。

### 13.2 實際 EL0 Exception 測試結果

執行 `exec user.img` 後，使用者回報共印出五組 Exception 資訊，其中一組實際輸出如下：

```text
Print SPSR_EL1 : 0x800003C0
Print ELR_EL1 : 0x08000210
Print ESR_EL1 : 0x56000000
```

| Register | 解讀 |
|---|---|
| SPSR_EL1 = 0x800003C0 | NZCV = 1000、DAIF = 1111、Mode = EL0t |
| ELR_EL1 = 0x08000210 | 位於 Initramfs 的 User Program 返回位址 |
| ESR_EL1 = 0x56000000 | AArch64 SVC #0 |

`cmp x0, #5` 會更新 NZCV，因此後續 SVC 的 SPSR 高位可能為 `0x8`（先前比較結果為負數），但 Mode 仍然是 EL0t。第一輪在 `cmp` 之前執行 SVC，依目前初始化流程預期 SPSR 為 `0x000003C0`；這是推算，不是額外記錄的實際輸出。

依六條指令與 ELR 推算，User Program 入口應為 `0x08000204`：

| 推算位址 | Instruction |
|---|---|
| 0x08000204 | mov x0, #0 |
| 0x08000208 | add x0, x0, #1 |
| 0x0800020C | svc #0 |
| 0x08000210 | cmp x0, #5 |
| 0x08000214 | b.lt loop |
| 0x08000218 | b hang |

實際指令位址仍需以 GDB Disassembly 核對，不能視為每次打包皆固定。

**為什麼五次後沒有 Shell Prompt？** 這不是本次的錯誤。User Program 已經執行 `hang: b hang`，CPU 一直停在 EL0。每次 SVC 只讓 CPU 暫時進入 EL1，Handler 完成後又回 EL0，而不是回到原本的 Shell。未來需要 Exit System Call、適當的 Kernel Context 與流程管理，才能回到 Shell。

## 14. GDB Debugging 與驗證方法

### 14.1 啟動 Debug 環境

Terminal 1：`make run-debug`

Terminal 2：`make gdb-kernel`

GDB 連線後設定 Hardware Breakpoint（Kernel 尚未透過 UART 載入時，避免在未載入的程式碼使用 Software Breakpoint）：

```gdb
hbreak exception_handler
continue
```

Terminal 3：從 `tools` 執行 `python3 send_kernel.py`。待傳輸完成後，再回 `lab3` 執行 `make run-socat`。

若 GDB 暫停在其他 CPU Core，可用 `info threads` 檢查，再選擇 Core 0 對應的 Thread（本次環境通常是 `thread 1`）。若停在 Bootloader 的 UART 等待迴圈，需先讓 QEMU 繼續執行並傳送 Kernel。

### 14.2 驗證 Vector Table

```bash
aarch64-linux-gnu-nm -n build/kernel/kernel8.elf | \
    grep -E 'exception_vector_table|EL1h|Lower_EL_AArch64'
```

```gdb
p/x $pc
p/x (unsigned long)$pc - (unsigned long)&exception_vector_table
```

在 Vector Entry（例如 `EL1h` 或 `Lower_EL_AArch64`）剛進入、尚未 branch 時檢查 PC 差值：EL1 SVC 應為 0x200，EL0 SVC 應為 0x400。若在共用 Handler 已經執行 branch，PC 差值不再等於 Vector Offset。

GDB 不一定暴露所有 System Register 名稱（曾遇到 `$VBAR_EL1` 無法直接讀取），此時可用 Kernel 的 `mrs` + UART 或相應的 QEMU/GDB Register 介面確認。

### 14.3 已進行的 Context Frame 驗證

開發時曾在 `save_all` 後與 `load_all` 後加入 `context_saved` / `context_restored` Label 以便下 Breakpoint（正式版本已可不保留）。

早期 GDB 觀察結果：

| 項目 | 觀察值 |
|---|---|
| 保存前 SP | 0x86820 |
| 保存後 SP | 0x86720 |
| Frame 大小 | 0x100 = 256 bytes |
| 原本 x0 | 0x0 |
| 原本 x1 | 0xA |
| 原本 x30 | 0x803D4 |
| Frame 中 x0 / x1 / x30 | 與上述值一致 |
| 恢復後 x0 / x1 / x30 | 與原本值一致 |
| ERET 後 PC | 0x803D8 |

這次實際抽查了 x0、x1、x30 及 Stack Frame 配置，並確認返回 PC；沒有逐一記錄全部 31 個 Register 或恢復後 SP 的實測值。因此不能宣稱完整 Register Coverage。

可使用以下指令進一步檢查：

```gdb
set $old_sp = $sp
info registers x0 x1 x30 sp pc
# 在 save_all 後停住
p/x (unsigned long)$old_sp - (unsigned long)$sp
p/x ((unsigned long)$sp & 0xf)
x/32gx $sp
# 在 load_all 後停住
info registers x0 x1 x30 sp pc
p/x (unsigned long)$sp - (unsigned long)$old_sp
```

### 14.4 建議的最終 EL0 追蹤（尚未逐項執行）

在 Kernel 初始 SVC 測試返回 Shell 後，設定 `hbreak enter_user_mode`，執行 `exec user.img`，再以 `si` 追蹤 ERET。核對：

- `x0` 傳入的 User Program 位址。
- ERET 後的 PC 等於 User Program 入口，SP 等於 `__user_stack_top`，CPU 處於 EL0（可在 GDB 的 PSTATE/CPSR 或可用的 QEMU Register 介面查看）。
- `x/6i $pc` 的六條指令符合 `program.S`。
- 在 Lower EL Vector Entry 觀察五次 SVC 的 x0 分別為 1～5。
- 最後 PC 留在 `hang` 的自分支指令，沒有進入第六次 SVC。

若需檢查目前 Kernel Assembly 的實際編譯結果：

```bash
aarch64-linux-gnu-objdump -d --disassemble=enter_user_mode \
    build/kernel/kernel8.elf
```

## 15. 完成項目與現有限制

| 項目 | 狀態 |
|---|---|
| EL2 → EL1 | 已實作；Kernel 已正常執行 |
| Vector Table / VBAR_EL1 | 已實作，早期 GDB 驗證 |
| EL1 SVC Handler | 已實測，成功返回原程式 |
| GPR Context Frame | 已實作，GDB 抽查及計數程式驗證 |
| User Stack | 已配置並以 nm 驗證大小與對齊 |
| EL1 → EL0 | 已由 EL0 SVC 的 SPSR 結果驗證 |
| User Program / Initramfs / exec | 已整合並實際觸發五次 SVC |
| User Program 返回 Shell | 尚未實作；本次非必要 |
| IRQ / FIQ / SError Handler | 尚未實作 |
| 完整 MMU / Process / ELF Loader | 尚未實作 |

依本次實作與回報測試，Basic Exercise 1 的主要功能已完成。尚未做完整評分測試或實體 Raspberry Pi 驗證。

後續擴充時注意：目前只保存 GPR，未保存 FP/SIMD；若 Kernel C Handler 使用 FP/SIMD 可能破壞使用者狀態，可考慮對可達的 Kernel C 程式加入 `-mgeneral-regs-only` 並完整重建。最新 Makefile 尚未加入此選項。Nested Exception 需要保存額外系統狀態；目前 CPIO Parser 未使用 archive 結束位址做完整 Bounds Check，不能安全執行不可信任的任意檔案。靜態 User Stack 也沒有 Guard Page 或 Memory Protection。以上是現階段限制，不代表本次已實作這些功能。

下一個階段為 Basic Exercise 2 — Interrupt，會加入 Core Timer IRQ；再後續才處理 Mini UART IRQ、排程及完整 System Call。
