// dyn's assembly. skry_dyn_call(Call *) makes a call, skry_dyn_entry is where closures' stubs jump.
// Offsets match native.zig's Call and Frame. On 64-bit Windows both say how they unwind, as nothing past one that
// doesn't is told of an exception, the handler for what nothing handled included.

#if defined(__APPLE__) || (defined(_WIN32) && defined(__i386__))
#define SYM(name) _##name
#else
#define SYM(name) name
#endif

#if defined(_WIN32) && defined(__i386__)
// It installs no handlers, which /safeseh needs said
    .def @feat.00
    .scl 3
    .type 0
    .endef
    .globl @feat.00
    .set @feat.00, 1
#endif

#if defined(_WIN32)
#define SEH(...) __VA_ARGS__
#else
#define SEH(...)
#endif

    .text

#if defined(__i386__)
    .intel_syntax noprefix

// The callee may pop, so EBP restores ESP.
    .p2align 4
    .globl SYM(skry_dyn_call)
SYM(skry_dyn_call):
    push ebp
    mov ebp, esp
    push ebx
    mov ebx, [ebp + 8]
    sub esp, [ebx + 8]
    and esp, -16
    mov eax, esp
    sub esp, 8
    push eax
    push ebx
    call dword ptr [ebx + 4]
    add esp, 16
    mov ecx, [ebx + 12]
    mov edx, [ebx + 16]
    call dword ptr [ebx]
    mov [ebx + 24], eax
    mov [ebx + 28], edx
    cmp dword ptr [ebx + 48], 0
    je 1f
    fstp qword ptr [ebx + 32]
1:
    lea esp, [ebp - 4]
    pop ebx
    pop ebp
    ret

// Returns popping the frame's pop bytes past the return address.
    .p2align 4
    .globl SYM(skry_dyn_entry)
SYM(skry_dyn_entry):
    push ebp
    mov ebp, esp
    push esi
    sub esp, 56
    and esp, -16
    mov esi, esp
    mov [esi], ecx
    mov [esi + 4], edx
    lea ecx, [ebp + 8]
    mov [esi + 8], ecx
    mov [esi + 16], eax
    sub esp, [eax]
    and esp, -16
    mov [esi + 12], esp
    sub esp, 12
    push esi
    call SYM(skry_dyn_dispatch)
    mov ecx, [esi + 48]
    cmp ecx, 1
    jne 1f
    fld dword ptr [esi + 32]
    jmp 2f
1:
    cmp ecx, 2
    jne 2f
    fld qword ptr [esi + 32]
2:
    mov eax, [esi + 20]
    mov edx, [esi + 24]
    mov ecx, [esi + 52]
    mov esi, [ebp - 4]
    mov esp, ebp
    pop ebp
    push ebx
    mov ebx, [esp + 4]
    mov [esp + ecx + 4], ebx
    pop ebx
    add esp, ecx
    ret

    .att_syntax prefix

#elif defined(__x86_64__) && defined(_WIN32)
    .intel_syntax noprefix

// Shadow space below the stack arguments for both calls.
    .p2align 4
    .globl skry_dyn_call
skry_dyn_call:
    .seh_proc skry_dyn_call
    push rbp
    .seh_pushreg rbp
    push rbx
    .seh_pushreg rbx
    sub rsp, 8
    .seh_stackalloc 8
    mov rbp, rsp
    .seh_setframe rbp, 0
    .seh_endprologue
    mov rbx, rcx
    sub rsp, [rbx + 16]
    and rsp, -16
    mov rcx, rbx
    mov rdx, rsp
    sub rsp, 32
    call qword ptr [rbx + 8]
    mov rcx, [rbx + 24]
    mov rdx, [rbx + 32]
    mov r8, [rbx + 40]
    mov r9, [rbx + 48]
    movq xmm0, qword ptr [rbx + 56]
    movq xmm1, qword ptr [rbx + 64]
    movq xmm2, qword ptr [rbx + 72]
    movq xmm3, qword ptr [rbx + 80]
    call qword ptr [rbx]
    mov [rbx + 88], rax
    mov [rbx + 96], rdx
    movq qword ptr [rbx + 104], xmm0
    movq qword ptr [rbx + 112], xmm1
    lea rsp, [rbp + 8]
    pop rbx
    pop rbp
    ret
    .seh_endproc

// The frame at RBP - 144, the caller's stack arguments past its shadow space.
    .p2align 4
    .globl skry_dyn_entry
skry_dyn_entry:
    .seh_proc skry_dyn_entry
    push rbp
    .seh_pushreg rbp
    sub rsp, 144
    .seh_stackalloc 144
    lea rbp, [rsp + 144]
    .seh_setframe rbp, 144
    .seh_endprologue
    mov [rsp], rcx
    mov [rsp + 8], rdx
    mov [rsp + 16], r8
    mov [rsp + 24], r9
    movq qword ptr [rsp + 32], xmm0
    movq qword ptr [rsp + 40], xmm1
    movq qword ptr [rsp + 48], xmm2
    movq qword ptr [rsp + 56], xmm3
    lea rax, [rbp + 48]
    mov [rsp + 64], rax
    mov [rsp + 80], r11
    mov rcx, rsp
    sub rsp, [r11]
    and rsp, -16
    mov [rcx + 72], rsp
    sub rsp, 32
    call skry_dyn_dispatch
    mov rax, [rbp - 56]
    movq xmm0, qword ptr [rbp - 40]
    lea rsp, [rbp]
    pop rbp
    ret
    .seh_endproc

    .att_syntax prefix

#elif defined(__x86_64__)

// AL bounds the vector registers for a variadic callee.
    .p2align 4
    .globl SYM(skry_dyn_call)
SYM(skry_dyn_call):
    pushq %rbp
    movq %rsp, %rbp
    pushq %rbx
    subq $8, %rsp
    movq %rdi, %rbx
    subq 16(%rbx), %rsp
    andq $-16, %rsp
    movq %rbx, %rdi
    movq %rsp, %rsi
    callq *8(%rbx)
    movq 24(%rbx), %rdi
    movq 32(%rbx), %rsi
    movq 40(%rbx), %rdx
    movq 48(%rbx), %rcx
    movq 56(%rbx), %r8
    movq 64(%rbx), %r9
    movq 72(%rbx), %xmm0
    movq 80(%rbx), %xmm1
    movq 88(%rbx), %xmm2
    movq 96(%rbx), %xmm3
    movq 104(%rbx), %xmm4
    movq 112(%rbx), %xmm5
    movq 120(%rbx), %xmm6
    movq 128(%rbx), %xmm7
    movl $8, %eax
    callq *(%rbx)
    movq %rax, 136(%rbx)
    movq %rdx, 144(%rbx)
    movq %xmm0, 152(%rbx)
    movq %xmm1, 160(%rbx)
    leaq -8(%rbp), %rsp
    popq %rbx
    popq %rbp
    retq

// The frame at RBP - 192.
    .p2align 4
    .globl SYM(skry_dyn_entry)
SYM(skry_dyn_entry):
    pushq %rbp
    movq %rsp, %rbp
    subq $192, %rsp
    movq %rdi, 0(%rsp)
    movq %rsi, 8(%rsp)
    movq %rdx, 16(%rsp)
    movq %rcx, 24(%rsp)
    movq %r8, 32(%rsp)
    movq %r9, 40(%rsp)
    movq %xmm0, 48(%rsp)
    movq %xmm1, 56(%rsp)
    movq %xmm2, 64(%rsp)
    movq %xmm3, 72(%rsp)
    movq %xmm4, 80(%rsp)
    movq %xmm5, 88(%rsp)
    movq %xmm6, 96(%rsp)
    movq %xmm7, 104(%rsp)
    leaq 16(%rbp), %rax
    movq %rax, 112(%rsp)
    movq %r11, 128(%rsp)
    movq %rsp, %rdi
    subq (%r11), %rsp
    andq $-16, %rsp
    movq %rsp, 120(%rdi)
    callq SYM(skry_dyn_dispatch)
    movq -56(%rbp), %rax
    movq -48(%rbp), %rdx
    movq -40(%rbp), %xmm0
    movq -32(%rbp), %xmm1
    movq %rbp, %rsp
    popq %rbp
    retq

#elif defined(__aarch64__)

    .p2align 2
    .globl SYM(skry_dyn_call)
SYM(skry_dyn_call):
    SEH(.seh_proc skry_dyn_call)
    stp x29, x30, [sp, #-32]!
    SEH(.seh_save_fplr_x 32)
    str x19, [sp, #16]
    SEH(.seh_save_reg x19, 16)
    mov x29, sp
    SEH(.seh_set_fp)
    SEH(.seh_endprologue)
    mov x19, x0
    ldr x9, [x19, #16]
    add x9, x9, #15
    and x9, x9, #-16
    sub sp, sp, x9
    mov x0, x19
    mov x1, sp
    ldr x16, [x19, #8]
    blr x16
    ldp x0, x1, [x19, #24]
    ldp x2, x3, [x19, #40]
    ldp x4, x5, [x19, #56]
    ldp x6, x7, [x19, #72]
    ldr x8, [x19, #88]
    ldp d0, d1, [x19, #96]
    ldp d2, d3, [x19, #112]
    ldp d4, d5, [x19, #128]
    ldp d6, d7, [x19, #144]
    ldr x16, [x19]
    blr x16
    stp x0, x1, [x19, #160]
    stp d0, d1, [x19, #176]
    stp d2, d3, [x19, #192]
    SEH(.seh_startepilogue)
    mov sp, x29
    SEH(.seh_set_fp)
    ldr x19, [sp, #16]
    SEH(.seh_save_reg x19, 16)
    ldp x29, x30, [sp], #32
    SEH(.seh_save_fplr_x 32)
    SEH(.seh_endepilogue)
    ret
    SEH(.seh_endproc)

// The frame at X29 - 224.
    .p2align 2
    .globl SYM(skry_dyn_entry)
SYM(skry_dyn_entry):
    SEH(.seh_proc skry_dyn_entry)
    stp x29, x30, [sp, #-16]!
    SEH(.seh_save_fplr_x 16)
    mov x29, sp
    SEH(.seh_set_fp)
    SEH(.seh_endprologue)
    sub sp, sp, #224
    stp x0, x1, [sp]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    str x8, [sp, #64]
    stp d0, d1, [sp, #72]
    stp d2, d3, [sp, #88]
    stp d4, d5, [sp, #104]
    stp d6, d7, [sp, #120]
    add x9, x29, #16
    str x9, [sp, #136]
    str x17, [sp, #152]
    mov x0, sp
    ldr x9, [x17]
    add x9, x9, #15
    and x9, x9, #-16
    sub sp, sp, x9
    mov x10, sp
    str x10, [x0, #144]
    bl SYM(skry_dyn_dispatch)
    sub x9, x29, #224
    ldp x0, x1, [x9, #160]
    ldp d0, d1, [x9, #176]
    ldp d2, d3, [x9, #192]
    SEH(.seh_startepilogue)
    mov sp, x29
    SEH(.seh_set_fp)
    ldp x29, x30, [sp], #16
    SEH(.seh_save_fplr_x 16)
    SEH(.seh_endepilogue)
    ret
    SEH(.seh_endproc)

#endif

#if defined(__linux__)
    .section .note.GNU-stack,"",%progbits
#endif
