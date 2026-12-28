/* Minimal VGA mode 13h animator boot sector (512 bytes, loaded at 0x7c00).
 * Fills the screen with base_color and animates a white bar across it,
 * forcing QEMU's 2D display surface to emit regular scanout updates. */
.code16
.globl _start
_start:
    cli
    xor %ax, %ax
    mov %ax, %ds
    mov $0x40, %ax
    mov %ax, %fs          # BIOS data segment: tick counter at 0x6c
    sti
    # mask IRQ1 (keyboard) so we can poll scancodes ourselves; IRQ0 timer
    # must keep running for the BIOS tick counter used below.
    in $0x21, %al
    or $0x02, %al
    out %al, $0x21
    mov $0x13, %ax
    int $0x10
    mov $0xa000, %ax
    mov %ax, %es
    xor %di, %di
    mov $64000, %cx
    movb base_color, %al
    cld
    rep stosb
    xor %bp, %bp
    mov $16, %bx
loop:
    # pace the animation at ~3 BIOS ticks (~165ms, ~6 fps) using hlt so the
    # guest stays mostly idle instead of burning a vCPU in a busy loop.
    mov %fs:0x6c, %si
w1: hlt
    mov %fs:0x6c, %ax
    sub %si, %ax
    cmp $3, %ax
    jb w1
    # poll PS/2 keyboard controller; any make code turns the screen white so
    # an external screenshot can prove end-to-end key injection.
    in $0x64, %al
    test $0x01, %al
    jz no_key
    test $0x20, %al
    jnz no_key
    in $0x60, %al
    test $0x80, %al
    jnz no_key
    movb $1, keyflag
no_key:
    cmpb $1, keyflag
    je white_out
    mov %bx, %si
    call draw_white
    mov %bp, %si
    call erase
    mov %bx, %bp
    add $4, %bx
    cmp $304, %bx
    jb loop
    mov $0, %bx
    jmp loop

white_out:
    mov $0xa000, %ax
    mov %ax, %es
    xor %di, %di
    mov $64000, %cx
    mov $0x0f, %al
    rep stosb
halt_loop:
    hlt
    jmp halt_loop

draw_white:
    mov $60, %dx
1:  mov %dx, %di
    imul $320, %di
    add %si, %di
    mov $16, %cx
    mov $0x0f, %al
    rep stosb
    inc %dx
    cmp $108, %dx
    jb 1b
    ret

erase:
    mov $60, %dx
1:  mov %dx, %di
    imul $320, %di
    add %si, %di
    mov $16, %cx
    movb base_color, %al
    rep stosb
    inc %dx
    cmp $108, %dx
    jb 1b
    ret

.org 0xf0
base_color:
    .byte 0x11
keyflag:
    .byte 0x00
.org 510
.word 0xaa55
