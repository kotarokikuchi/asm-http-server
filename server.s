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
#   - HEAD recebe só os cabeçalhos (guardamos também os 4 primeiros bytes).
#   - Depois de responder fazemos shutdown(SHUT_WR) e só damos close() quando
#     o cliente fecha o lado dele: fechar com dados não lidos geraria RST e
#     o cliente poderia perder a resposta.
#   - Tempo limite: a requisição completa tem que chegar em até TIMEOUT
#     segundos após a conexão, e o cliente tem mais TIMEOUT segundos para
#     fechar depois da resposta. Quem estoura o prazo é fechado. Cada thread
#     mantém suas conexões numa lista ordenada por prazo (a mais antiga na
#     frente), então só precisa olhar a primeira.
#   - Se os file descriptors acabarem (EMFILE), a thread para de escutar por
#     ACCEPT_RETRY_MS em vez de girar em falso no epoll_wait.
#
# Build:  as server.s -o server.o && ld server.o -o server
# Opções: as --defsym PORT=8080 --defsym THREADS=8 --defsym TIMEOUT=10 server.s -o server.o
#         --defsym DEV=1  inclui script de live reload no HTML (usado pelo dev.sh)

        .intel_syntax noprefix

# ---- Números das syscalls (x86-64) ----
        .set SYS_READ,          0
        .set SYS_WRITE,         1
        .set SYS_CLOSE,         3
        .set SYS_MMAP,          9
        .set SYS_SOCKET,        41
        .set SYS_SENDTO,        44
        .set SYS_SHUTDOWN,      48
        .set SYS_BIND,          49
        .set SYS_LISTEN,        50
        .set SYS_SETSOCKOPT,    54
        .set SYS_CLONE,         56
        .set SYS_CLOCK_GETTIME, 228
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
        .set SHUT_WR,        1
        .set EINTR,          4
        .set EAGAIN,         11
        .set EACCES,         13
        .set EADDRINUSE,     98
        .set ECONNABORTED,   103
        .set RLIMIT_NOFILE,  7
        .set CLOCK_MONOTONIC, 1

        # epoll
        .set EPOLL_CTL_ADD,  1
        .set EPOLL_CTL_DEL,  2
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
        #   [rsp + LIST_HEAD]   fd da conexão com o prazo mais próximo (-1 = lista vazia)
        #   [rsp + LIST_TAIL]   fd da conexão com o prazo mais distante
        #   [rsp + NOW_OFF]     struct timespec: relógio lido após cada epoll_wait
        #   [rsp + EVENTS_OFF]  vetor de eventos do epoll_wait
        #   [rsp + BUF_OFF]     buffer de leitura
        .set LIST_HEAD,      12
        .set LIST_TAIL,      16
        .set NOW_OFF,        24
        .set EVENTS_OFF,     40
        .set BUF_OFF,        EVENTS_OFF + MAX_EVENTS * EVENT_SIZE
        .set FRAME_SIZE,     BUF_OFF + BUF_SIZE

        # Estado por conexão, indexado pelo número do fd (32 bytes cada):
        .set MAX_FDS,        1048576
        .set STATE_SHIFT,    5            # log2 do tamanho de cada entrada
        .set ST_WINDOW,      0    # últimos 4 bytes recebidos (janela para achar "\r\n\r\n")
        .set ST_METHOD,      4    # 4 primeiros bytes da requisição (o método), ou DRAINING
        .set ST_DEADLINE,    8    # prazo: segundo (CLOCK_MONOTONIC) em que a conexão expira
        .set ST_NEXT,        12   # fd seguinte na lista de prazos da thread (-1 = fim)
        .set ST_PREV,        16   # fd anterior na lista (-1 = início)
        .set DRAINING,       -1       # já respondemos: só descartamos o que chegar
        .set METHOD_HEAD,    0x48454144   # "HEAD"

        # Sem fds para aceitar conexões: tenta de novo após este intervalo
        .set ACCEPT_RETRY_MS, 100

        .ifndef PORT
        .set PORT, 80
        .endif

        .ifndef THREADS
        .set THREADS, 4
        .endif

        .if (PORT < 1) || (PORT > 65535)
        .error "PORT deve estar entre 1 e 65535"
        .endif

        .ifndef TIMEOUT
        .set TIMEOUT, 10                  # segundos
        .endif

        .if (TIMEOUT < 1) || (TIMEOUT > 86400)
        .error "TIMEOUT deve estar entre 1 e 86400 segundos"
        .endif

        .if THREADS < 1
        .error "THREADS deve ser no minimo 1"
        .endif

# Emite um número em decimal (até 5 dígitos), calculado em tempo de montagem
        .macro DECIMAL val
        .if (\val) >= 10000
        .byte '0' + ((\val) / 10000)
        .endif
        .if (\val) >= 1000
        .byte '0' + (((\val) / 1000) % 10)
        .endif
        .if (\val) >= 100
        .byte '0' + (((\val) / 100) % 10)
        .endif
        .if (\val) >= 10
        .byte '0' + (((\val) / 10) % 10)
        .endif
        .byte '0' + ((\val) % 10)
        .endm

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

response:
        .ascii "HTTP/1.1 200 OK\r\n"
        .ascii "Content-Type: text/html; charset=utf-8\r\n"
        .ascii "Content-Length: "
        # Content-Length calculado em tempo de montagem. O corpo vem DEPOIS
        # deste ponto, então o tamanho ainda não é conhecido aqui: o montador
        # resolve as expressões abaixo no final. Como ".if" não funciona com
        # valores ainda desconhecidos, são sempre 4 posições, com espaço no
        # lugar dos zeros à esquerda (espaços extras após ":" são válidos).
        # Comparações valem -1 (todos os bits) quando verdadeiras: servem de máscara.
        .byte ' ' + ((body_end - body >= 1000) & ('0' - ' ' + (body_end - body) / 1000))
        .byte ' ' + ((body_end - body >= 100) & ('0' - ' ' + ((body_end - body) / 100) % 10))
        .byte ' ' + ((body_end - body >= 10) & ('0' - ' ' + ((body_end - body) / 10) % 10))
        .byte '0' + (body_end - body) % 10
        .ascii "\r\n"
        .ascii "Connection: close\r\n"
        .ascii "\r\n"
body:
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
body_end:
        .set HEADERS_LEN,  body - response        # o que um HEAD recebe
        .set RESPONSE_LEN, body_end - response

        .if body_end - body >= 10000
        .error "HTML maior que 9999 bytes: estenda o calculo do Content-Length"
        .endif

msg_ok:
        .ascii "Servidor HTTP em Assembly (epoll) rodando. Abra http://localhost:"
        DECIMAL PORT
        .ascii "/ no navegador.\n"
msg_ok_end:

msg_perm:
        .ascii "Erro: sem permissao para usar a porta "
        DECIMAL PORT
        .ascii " (portas abaixo de 1024 exigem root ou CAP_NET_BIND_SERVICE).\n"
msg_perm_end:

msg_inuse:
        .ascii "Erro: a porta "
        DECIMAL PORT
        .ascii " ja esta em uso.\n"
msg_inuse_end:

msg_err:
        .ascii "Erro: nao foi possivel iniciar o servidor.\n"
msg_err_end:

# =====================================================================
        .section .bss
        # Estado de cada conexão (ver ST_*). Cada fd pertence a uma
        # única thread: sem disputa.
        # (.bss não ocupa espaço no binário; páginas só são alocadas quando usadas)
        .lcomm conn_state, MAX_FDS << STATE_SHIFT

# =====================================================================
        .section .text

# reg = endereço do estado da conexão fd (registrador de 64 bits). Usa r11.
        .macro STATE_PTR reg, fd
        mov     r11, \fd
        shl     r11, STATE_SHIFT
        lea     \reg, [rip + conn_state]
        add     \reg, r11
        .endm

# Tira da lista de prazos a conexão cujo estado está em rdi.
# Usa rax, rcx, rdx, r11.
        .macro LIST_REMOVE
        mov     eax, dword ptr [rdi + ST_PREV]
        mov     ecx, dword ptr [rdi + ST_NEXT]
        cmp     eax, -1
        jne     101f
        mov     dword ptr [rsp + LIST_HEAD], ecx    # era a primeira
        jmp     102f
101:
        STATE_PTR rdx, rax
        mov     dword ptr [rdx + ST_NEXT], ecx
102:
        cmp     ecx, -1
        jne     103f
        mov     dword ptr [rsp + LIST_TAIL], eax    # era a última
        jmp     104f
103:
        STATE_PTR rdx, rcx
        mov     dword ptr [rdx + ST_PREV], eax
104:
        .endm

# Põe a conexão r13 (estado em rdi) no fim da lista, com prazo = agora + TIMEOUT.
# Como o relógio só anda para frente, a lista fica sempre ordenada por prazo.
# Usa rax, rdx, r11.
        .macro LIST_APPEND
        mov     eax, dword ptr [rsp + NOW_OFF]
        add     eax, TIMEOUT
        mov     dword ptr [rdi + ST_DEADLINE], eax
        mov     eax, dword ptr [rsp + LIST_TAIL]
        mov     dword ptr [rdi + ST_PREV], eax
        mov     dword ptr [rdi + ST_NEXT], -1
        cmp     eax, -1
        jne     105f
        mov     dword ptr [rsp + LIST_HEAD], r13d   # lista estava vazia
        jmp     106f
105:
        STATE_PTR rdx, rax
        mov     dword ptr [rdx + ST_NEXT], r13d
106:
        mov     dword ptr [rsp + LIST_TAIL], r13d
        .endm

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
        js      bind_fail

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
#   r13 = fd sendo tratado     rbp = 1 se esta thread parou de escutar (sem fds)
# =====================================================================
worker:
        sub     rsp, FRAME_SIZE
        xor     ebp, ebp
        mov     dword ptr [rsp + LIST_HEAD], -1
        mov     dword ptr [rsp + LIST_TAIL], -1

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
        # epoll_wait(ep, events, MAX_EVENTS, timeout em ms)
        # timeout = -1 (espera para sempre) se não houver conexões; senão,
        # o tempo até o prazo mais próximo (o da primeira da lista).
        mov     r10, -1
        mov     eax, dword ptr [rsp + LIST_HEAD]
        cmp     eax, -1
        je      1f
        STATE_PTR rdx, rax
        mov     r10d, dword ptr [rdx + ST_DEADLINE]
        sub     r10d, dword ptr [rsp + NOW_OFF]
        cmp     r10d, 1
        jge     3f
        mov     r10d, 1
3:
        imul    r10d, r10d, 1000
1:
        # Se paramos de escutar por falta de fds, acorda no máximo após
        # ACCEPT_RETRY_MS (comparação sem sinal: -1 conta como "infinito").
        test    ebp, ebp
        jz      2f
        cmp     r10d, ACCEPT_RETRY_MS
        jbe     2f
        mov     r10d, ACCEPT_RETRY_MS
2:
        mov     eax, SYS_EPOLL_WAIT
        mov     rdi, r15
        lea     rsi, [rsp + EVENTS_OFF]
        mov     edx, MAX_EVENTS
        syscall
        mov     r14, rax

        # clock_gettime(CLOCK_MONOTONIC, &now): uma leitura por volta do loop
        mov     eax, SYS_CLOCK_GETTIME
        mov     edi, CLOCK_MONOTONIC
        lea     rsi, [rsp + NOW_OFF]
        syscall

        test    ebp, ebp
        jz      2f
        # volta a escutar: epoll_ctl(ep, ADD, listen_fd, ...). Se ainda não
        # houver fds, o accept falha de novo e pausamos outra vez.
        mov     dword ptr [rsp], EPOLLIN | EPOLLEXCLUSIVE
        mov     qword ptr [rsp + 4], r12
        mov     eax, SYS_EPOLL_CTL
        mov     rdi, r15
        mov     esi, EPOLL_CTL_ADD
        mov     rdx, r12
        mov     r10, rsp
        syscall
        test    rax, rax
        js      2f                          # falhou: tenta no próximo ciclo
        xor     ebp, ebp
2:
        test    r14, r14
        jle     expire                      # EINTR / timeout: nenhum evento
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

# ---- fecha as conexões com prazo vencido (sempre as primeiras da lista) ----
expire:
        mov     eax, dword ptr [rsp + LIST_HEAD]
        cmp     eax, -1
        je      event_loop
        mov     r13d, eax
        STATE_PTR rdi, r13
        mov     eax, dword ptr [rdi + ST_DEADLINE]
        cmp     eax, dword ptr [rsp + NOW_OFF]
        jg      event_loop                  # a mais antiga ainda está no prazo
        LIST_REMOVE
        mov     eax, SYS_CLOSE
        mov     rdi, r13
        syscall
        jmp     expire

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
        js      accept_error
        mov     r13, rax

        cmp     r13, MAX_FDS                # fora da tabela de estado: recusa
        jae     close_new

        STATE_PTR rax, r13
        mov     qword ptr [rax], 0          # zera janela e método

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
        js      close_new
        STATE_PTR rdi, r13
        LIST_APPEND                         # começa a contar o prazo da requisição
        jmp     do_accept
close_new:
        mov     eax, SYS_CLOSE
        mov     rdi, r13
        syscall
        jmp     do_accept

accept_error:
        cmp     rax, -EAGAIN
        je      event_done                  # fila vazia (ou outra thread pegou)
        cmp     rax, -ECONNABORTED
        je      do_accept                   # cliente desistiu: tenta a próxima
        cmp     rax, -EINTR
        je      do_accept
        # EMFILE/ENFILE/ENOMEM...: não dá para aceitar agora. A conexão segue
        # na fila e o socket de escuta continuaria "pronto", fazendo o
        # epoll_wait retornar sem parar (100% de CPU). Então tiramos o socket
        # da epoll desta thread; o event_loop o recoloca após ACCEPT_RETRY_MS.
        mov     eax, SYS_EPOLL_CTL
        mov     rdi, r15
        mov     esi, EPOLL_CTL_DEL
        mov     rdx, r12
        xor     r10d, r10d
        syscall
        mov     ebp, 1
        jmp     event_done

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

        STATE_PTR rdi, r13                  # rdi = estado desta conexão
        mov     r8d, dword ptr [rdi + ST_METHOD]
        cmp     r8d, DRAINING
        je      event_done                  # já respondida: descarta o que chegou

        # Procura "\r\n\r\n" com janela deslizante de 4 bytes:
        #   edx = (edx << 8) | byte   -> edx == 0x0D0A0D0A marca o fim do cabeçalho
        # r8d junta do mesmo jeito os 4 PRIMEIROS bytes (para de deslocar
        # quando o byte mais alto é preenchido).
        lea     rsi, [rsp + BUF_OFF]
        mov     rcx, rax
        mov     edx, dword ptr [rdi + ST_WINDOW]
scan:
        mov     al, byte ptr [rsi]
        shl     edx, 8
        mov     dl, al
        test    r8d, 0xFF000000
        jnz     1f
        shl     r8d, 8
        mov     r8b, al
1:
        cmp     edx, 0x0D0A0D0A
        je      request_complete
        inc     rsi
        dec     rcx
        jnz     scan
        mov     dword ptr [rdi + ST_WINDOW], edx    # requisição incompleta: guarda e espera
        mov     dword ptr [rdi + ST_METHOD], r8d
        jmp     event_done

request_complete:
        mov     dword ptr [rdi + ST_METHOD], DRAINING

        # HEAD recebe só os cabeçalhos; qualquer outro método, a página.
        mov     edx, RESPONSE_LEN
        cmp     r8d, METHOD_HEAD
        jne     1f
        mov     edx, HEADERS_LEN
1:
        # sendto(client, response, len, MSG_NOSIGNAL, NULL, 0)
        # A resposta é pequena (algumas centenas de bytes) e cabe inteira no
        # buffer de envio de um socket recém-aberto, então um único envio basta.
        mov     eax, SYS_SENDTO
        mov     rdi, r13
        lea     rsi, [rip + response]
        mov     r10d, MSG_NOSIGNAL
        xor     r8d, r8d
        xor     r9d, r9d
        syscall
        test    rax, rax
        js      close_client

        # shutdown(client, SHUT_WR): envia o FIN, mas mantém o fd aberto até o
        # cliente fechar (read == 0). Um close() agora, com dados ainda por
        # ler (corpo de POST, outra requisição), faria o kernel mandar RST.
        mov     eax, SYS_SHUTDOWN
        mov     rdi, r13
        mov     esi, SHUT_WR
        syscall
        test    rax, rax
        js      close_client

        # Novo prazo, agora para o cliente fechar: vai para o fim da lista.
        STATE_PTR rdi, r13
        LIST_REMOVE
        LIST_APPEND
        jmp     event_done

close_client:
        STATE_PTR rdi, r13
        LIST_REMOVE
        # close() também remove o fd da epoll automaticamente
        mov     eax, SYS_CLOSE
        mov     rdi, r13
        syscall
        jmp     event_done

bind_fail:
        lea     rsi, [rip + msg_perm]
        mov     edx, msg_perm_end - msg_perm
        cmp     rax, -EACCES
        je      die
        lea     rsi, [rip + msg_inuse]
        mov     edx, msg_inuse_end - msg_inuse
        cmp     rax, -EADDRINUSE
        je      die

fail:
        lea     rsi, [rip + msg_err]
        mov     edx, msg_err_end - msg_err
die:
        # write(2, rsi, edx); exit_group(1)
        mov     eax, SYS_WRITE
        mov     edi, 2
        syscall

        mov     eax, SYS_EXIT_GROUP
        mov     edi, 1
        syscall
