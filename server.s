# server.s - Servidor HTTP "Hello, World!" com epoll + threads, em Assembly x86-64 (Linux)
# Sem libc: apenas syscalls diretas.
#
# Modelo:
#   - A thread principal cria o socket de escuta (não bloqueante) e dispara
#     THREADS-1 threads com clone(); depois ela mesma também vira worker.
#   - Cada thread tem a SUA instância epoll e um event loop próprio.
#   - O socket de escuta é registrado em todas com EPOLLEXCLUSIVE: o kernel
#     acorda só uma thread por conexão nova (sem "thundering herd").
#   - Cada conexão aceita fica na epoll da thread que a aceitou. Sockets são
#     não bloqueantes: conexão lenta/ociosa não prende thread nenhuma, só
#     ocupa um file descriptor.
#   - O fim da requisição (\r\n\r\n) é detectado mesmo que chegue em vários
#     pedaços: guardamos os últimos 4 bytes recebidos de cada fd.
#
# Build:  as server.s -o server.o && ld server.o -o server
# Opções: as --defsym PORT=8080 --defsym THREADS=8 server.s -o server.o
#         --defsym DEV=1  inclui script de live reload no HTML (usado pelo dev.sh)

        .intel_syntax noprefix

# ---- Números das syscalls (x86-64) ----
        .set SYS_READ,          0
        .set SYS_WRITE,         1
        .set SYS_CLOSE,         3
        .set SYS_MMAP,          9
        .set SYS_SOCKET,        41
        .set SYS_SENDTO,        44
        .set SYS_BIND,          49
        .set SYS_LISTEN,        50
        .set SYS_SETSOCKOPT,    54
        .set SYS_CLONE,         56
        .set SYS_EXIT_GROUP,    231   # encerra TODAS as threads do processo
        .set SYS_EPOLL_WAIT,    232
        .set SYS_EPOLL_CTL,     233
        .set SYS_ACCEPT4,       288
        .set SYS_EPOLL_CREATE1, 291
        .set SYS_PRLIMIT64,     302

# ---- Constantes ----
        .set AF_INET,        2
        .set SOCK_STREAM,    1
        .set SOCK_NONBLOCK,  0x800
        .set SOL_SOCKET,     1
        .set SO_REUSEADDR,   2
        .set MSG_NOSIGNAL,   0x4000   # evita SIGPIPE se o cliente fechar antes
        .set EAGAIN,         11
        .set RLIMIT_NOFILE,  7

        # epoll
        .set EPOLL_CTL_ADD,  1
        .set EPOLLIN,        0x001
        .set EPOLLRDHUP,     0x2000
        .set EPOLLEXCLUSIVE, 0x10000000
        .set EVENT_SIZE,     12       # struct epoll_event é "packed" no x86-64:
                                      #   uint32 events; uint64 data
        .set MAX_EVENTS,     64

        # mmap
        .set PROT_RW,        0x3      # PROT_READ | PROT_WRITE
        .set MAP_PRIV_ANON,  0x22     # MAP_PRIVATE | MAP_ANONYMOUS

        # clone: flags de uma thread "de verdade" (as mesmas que o pthread usa)
        .set CLONE_VM,       0x00000100   # mesma memória
        .set CLONE_FS,       0x00000200
        .set CLONE_FILES,    0x00000400   # mesma tabela de file descriptors
        .set CLONE_SIGHAND,  0x00000800
        .set CLONE_THREAD,   0x00010000   # mesmo PID (thread group)
        .set CLONE_SYSVSEM,  0x00040000
        .set CLONE_FLAGS, CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_SYSVSEM

        .set STACK_SIZE,     65536    # pilha de cada thread
        .set BUF_SIZE,       4096     # buffer de leitura

        # Layout do frame de cada worker (na pilha da thread):
        #   [rsp + 0]           epoll_event temporário p/ epoll_ctl (12 bytes)
        #   [rsp + EVENTS_OFF]  vetor de eventos do epoll_wait
        #   [rsp + BUF_OFF]     buffer de leitura
        .set EVENTS_OFF,     16
        .set BUF_OFF,        EVENTS_OFF + MAX_EVENTS * EVENT_SIZE
        .set FRAME_SIZE,     BUF_OFF + BUF_SIZE

        # Estado por conexão, indexado pelo número do fd
        .set MAX_FDS,        1048576

        .ifndef PORT
        .set PORT, 80
        .endif

        .ifndef THREADS
        .set THREADS, 4
        .endif

# =====================================================================
        .section .data

# struct sockaddr_in (16 bytes)
sockaddr:
        .word AF_INET                                   # sin_family
        .byte (PORT >> 8) & 0xff, PORT & 0xff           # sin_port (big-endian)
        .long 0                                         # sin_addr = INADDR_ANY (0.0.0.0)
        .quad 0                                         # sin_zero

reuse_opt:
        .long 1

# struct rlimit { rlim_cur, rlim_max }
rlimit:
        .quad 0, 0

# Conteúdo HTML (macro para ser usado na medição do tamanho e na resposta)
        .macro HTML_BODY
        .ascii "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Hello</title></head>"
        .ascii "<body><h1>Hello, World!</h1><p>Servido por Assembly x86-64!!!!</p>"
        .ifdef DEV
        # Live reload (só na build de desenvolvimento, --defsym DEV=1):
        # a cada 1s busca a página de novo; se o HTML mudou (servidor foi
        # recompilado com outro conteúdo), recarrega a aba. Erros de rede
        # durante o restart do servidor são ignorados.
        .ascii "<script>(async()=>{const g=async()=>(await fetch(location.href,{cache:'no-store'})).text();"
        .ascii "const o=await g();setInterval(async()=>{try{if(await g()!==o)location.reload()}catch(e){}},1000)})()</script>"
        .endif
        .ascii "</body></html>\n"
        .endm

# Cópia usada apenas para medir o tamanho (Content-Length precisa ser
# conhecido antes do corpo aparecer na resposta)
body:
        HTML_BODY
body_end:
        .set BODY_LEN, body_end - body

response:
        .ascii "HTTP/1.1 200 OK\r\n"
        .ascii "Content-Type: text/html; charset=utf-8\r\n"
        .ascii "Content-Length: "
        # Content-Length calculado em tempo de montagem (até 4 dígitos)
        .if BODY_LEN >= 10000
        .error "HTML maior que 9999 bytes: estenda o calculo do Content-Length"
        .endif
        .if BODY_LEN >= 1000
        .byte '0' + (BODY_LEN / 1000)
        .endif
        .if BODY_LEN >= 100
        .byte '0' + ((BODY_LEN / 100) % 10)
        .endif
        .if BODY_LEN >= 10
        .byte '0' + ((BODY_LEN / 10) % 10)
        .endif
        .byte '0' + (BODY_LEN % 10)
        .ascii "\r\n"
        .ascii "Connection: close\r\n"
        .ascii "\r\n"
        HTML_BODY
response_end:
        .set RESPONSE_LEN, response_end - response

msg_ok:
        .ascii "Servidor HTTP em Assembly (epoll) rodando. Abra http://localhost/ no navegador.\n"
msg_ok_end:

msg_err:
        .ascii "Erro: nao foi possivel iniciar (porta 80 exige root/CAP_NET_BIND_SERVICE).\n"
msg_err_end:

# =====================================================================
        .section .bss
        # Últimos 4 bytes recebidos de cada conexão (janela deslizante para
        # achar "\r\n\r\n"). Cada fd pertence a uma única thread: sem disputa.
        # (.bss não ocupa espaço no binário; páginas só são alocadas quando usadas)
        .lcomm conn_state, MAX_FDS * 4

# =====================================================================
        .section .text
        .globl _start

_start:
        # ---- aumenta o limite de fds abertos: soft = hard ----
        # prlimit64(0, RLIMIT_NOFILE, NULL, &rlimit)  -> lê
        mov     eax, SYS_PRLIMIT64
        xor     edi, edi
        mov     esi, RLIMIT_NOFILE
        xor     edx, edx
        lea     r10, [rip + rlimit]
        syscall
        test    rax, rax
        js      1f
        mov     rax, [rip + rlimit + 8]
        mov     [rip + rlimit], rax
        # prlimit64(0, RLIMIT_NOFILE, &rlimit, NULL)  -> grava
        mov     eax, SYS_PRLIMIT64
        xor     edi, edi
        mov     esi, RLIMIT_NOFILE
        lea     rdx, [rip + rlimit]
        xor     r10d, r10d
        syscall                             # se falhar, segue com o limite atual
1:
        # socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0)
        mov     eax, SYS_SOCKET
        mov     edi, AF_INET
        mov     esi, SOCK_STREAM | SOCK_NONBLOCK
        xor     edx, edx
        syscall
        test    rax, rax
        js      fail
        mov     r12, rax                    # r12 = socket de escuta (herdado pelas threads)

        # setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &1, 4)
        mov     eax, SYS_SETSOCKOPT
        mov     rdi, r12
        mov     esi, SOL_SOCKET
        mov     edx, SO_REUSEADDR
        lea     r10, [rip + reuse_opt]
        mov     r8d, 4
        syscall

        # bind(fd, &sockaddr, 16)
        mov     eax, SYS_BIND
        mov     rdi, r12
        lea     rsi, [rip + sockaddr]
        mov     edx, 16
        syscall
        test    rax, rax
        js      fail

        # listen(fd, 4096)
        mov     eax, SYS_LISTEN
        mov     rdi, r12
        mov     esi, 4096
        syscall
        test    rax, rax
        js      fail

        # mensagem de inicialização no stdout
        mov     eax, SYS_WRITE
        mov     edi, 1
        lea     rsi, [rip + msg_ok]
        mov     edx, msg_ok_end - msg_ok
        syscall

        # ---- cria THREADS-1 threads; a principal será a última worker ----
        mov     r14d, THREADS - 1
spawn_loop:
        test    r14d, r14d
        jz      worker

        # mmap(NULL, STACK_SIZE, RW, PRIVATE|ANON, -1, 0) -> pilha da nova thread
        mov     eax, SYS_MMAP
        xor     edi, edi
        mov     esi, STACK_SIZE
        mov     edx, PROT_RW
        mov     r10d, MAP_PRIV_ANON
        mov     r8, -1
        xor     r9d, r9d
        syscall
        test    rax, rax
        js      fail

        # clone(flags, topo_da_pilha, NULL, NULL, 0)
        # A pilha cresce para baixo, então passamos o FIM da região.
        lea     rsi, [rax + STACK_SIZE]
        mov     eax, SYS_CLONE
        mov     edi, CLONE_FLAGS
        xor     edx, edx
        xor     r10d, r10d
        xor     r8d, r8d
        syscall
        test    rax, rax
        js      fail
        jz      worker                      # rax == 0: thread filha (já na pilha nova)
        dec     r14d                        # rax > 0: thread principal, cria a próxima
        jmp     spawn_loop

# =====================================================================
# Event loop: executado por TODAS as threads.
# Registradores (syscall só altera rax, rcx e r11; o resto é preservado):
#   r12 = socket de escuta     r15 = epoll desta thread
#   rbx = evento atual         r14 = eventos restantes no lote
#   r13 = fd sendo tratado
# =====================================================================
worker:
        sub     rsp, FRAME_SIZE

        # epoll_create1(0)
        mov     eax, SYS_EPOLL_CREATE1
        xor     edi, edi
        syscall
        test    rax, rax
        js      fail
        mov     r15, rax

        # epoll_ctl(ep, ADD, listen_fd, {EPOLLIN | EPOLLEXCLUSIVE, data = listen_fd})
        mov     dword ptr [rsp], EPOLLIN | EPOLLEXCLUSIVE
        mov     qword ptr [rsp + 4], r12
        mov     eax, SYS_EPOLL_CTL
        mov     rdi, r15
        mov     esi, EPOLL_CTL_ADD
        mov     rdx, r12
        mov     r10, rsp
        syscall
        test    rax, rax
        js      fail

event_loop:
        # epoll_wait(ep, events, MAX_EVENTS, -1)
        mov     eax, SYS_EPOLL_WAIT
        mov     rdi, r15
        lea     rsi, [rsp + EVENTS_OFF]
        mov     edx, MAX_EVENTS
        mov     r10, -1
        syscall
        test    rax, rax
        jle     event_loop                  # EINTR / nada: espera de novo
        mov     r14, rax
        lea     rbx, [rsp + EVENTS_OFF]

next_event:
        mov     r13, qword ptr [rbx + 4]    # data = fd
        cmp     r13, r12
        je      do_accept
        jmp     handle_client

event_done:
        add     rbx, EVENT_SIZE
        dec     r14
        jnz     next_event
        jmp     event_loop

# ---- nova(s) conexão(ões): aceita até a fila esvaziar (EAGAIN) ----
do_accept:
        # accept4(listen_fd, NULL, NULL, SOCK_NONBLOCK)
        mov     eax, SYS_ACCEPT4
        mov     rdi, r12
        xor     esi, esi
        xor     edx, edx
        mov     r10d, SOCK_NONBLOCK
        syscall
        test    rax, rax
        js      event_done                  # EAGAIN: fila vazia (ou outra thread pegou)
        mov     r13, rax

        cmp     r13, MAX_FDS                # fora da tabela de estado: recusa
        jae     close_new

        lea     rax, [rip + conn_state]
        mov     dword ptr [rax + r13 * 4], 0

        # epoll_ctl(ep, ADD, client, {EPOLLIN | EPOLLRDHUP, data = client})
        mov     dword ptr [rsp], EPOLLIN | EPOLLRDHUP
        mov     qword ptr [rsp + 4], r13
        mov     eax, SYS_EPOLL_CTL
        mov     rdi, r15
        mov     esi, EPOLL_CTL_ADD
        mov     rdx, r13
        mov     r10, rsp
        syscall
        test    rax, rax
        jns     do_accept
close_new:
        mov     eax, SYS_CLOSE
        mov     rdi, r13
        syscall
        jmp     do_accept

# ---- dados (ou fechamento) de um cliente ----
handle_client:
        # read(client, buf, BUF_SIZE)
        mov     eax, SYS_READ
        mov     rdi, r13
        lea     rsi, [rsp + BUF_OFF]
        mov     edx, BUF_SIZE
        syscall
        cmp     rax, -EAGAIN
        je      event_done                  # nada para ler agora
        test    rax, rax
        jle     close_client                # 0 = cliente fechou; < 0 = erro

        # Procura "\r\n\r\n" com janela deslizante de 4 bytes:
        #   edx = (edx << 8) | byte   -> edx == 0x0D0A0D0A marca o fim do cabeçalho
        lea     rsi, [rsp + BUF_OFF]
        mov     rcx, rax
        lea     rdi, [rip + conn_state]
        mov     edx, dword ptr [rdi + r13 * 4]
scan:
        shl     edx, 8
        mov     dl, byte ptr [rsi]
        cmp     edx, 0x0D0A0D0A
        je      request_complete
        inc     rsi
        dec     rcx
        jnz     scan
        mov     dword ptr [rdi + r13 * 4], edx   # requisição incompleta: guarda e espera
        jmp     event_done

request_complete:
        # sendto(client, response, len, MSG_NOSIGNAL, NULL, 0)
        # A resposta é pequena (< 400 bytes) e cabe inteira no buffer de envio
        # de um socket recém-aberto, então um único envio basta.
        mov     eax, SYS_SENDTO
        mov     rdi, r13
        lea     rsi, [rip + response]
        mov     edx, RESPONSE_LEN
        mov     r10d, MSG_NOSIGNAL
        xor     r8d, r8d
        xor     r9d, r9d
        syscall

close_client:
        # close() também remove o fd da epoll automaticamente
        mov     eax, SYS_CLOSE
        mov     rdi, r13
        syscall
        jmp     event_done

fail:
        mov     eax, SYS_WRITE
        mov     edi, 2
        lea     rsi, [rip + msg_err]
        mov     edx, msg_err_end - msg_err
        syscall

        mov     eax, SYS_EXIT_GROUP
        mov     edi, 1
        syscall
