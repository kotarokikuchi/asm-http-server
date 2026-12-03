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
#   - Corpo da requisição: é lido e descartado, seja com "Content-Length"
#     ou com "Transfer-Encoding: chunked"; a resposta sai quando o corpo
#     termina. "Expect: 100-continue" recebe "100 Continue". Corpo
#     malformado (tamanho inválido etc.) recebe "400 Bad Request".
#   - Keep-alive: a conexão fica aberta para a próxima requisição (padrão
#     no HTTP/1.1; no HTTP/1.0 só com "Connection: keep-alive"). Várias
#     requisições no mesmo pacote (pipelining) são respondidas em sequência.
#   - Nos outros casos ("Connection: close", HTTP/1.0, erro 400/408)
#     respondemos, fazemos shutdown(SHUT_WR) e só damos close() quando o
#     cliente fecha o lado dele: fechar com dados não lidos geraria RST e o
#     cliente poderia perder a resposta.
#   - Tempo limite: os cabeçalhos de cada requisição têm que chegar em até
#     TIMEOUT segundos (contados da conexão ou da resposta anterior); durante
#     o corpo, o prazo é renovado a cada leitura. O cliente
#     tem TIMEOUT segundos para fechar depois de uma resposta com
#     "Connection: close". Quem estoura o prazo com uma requisição pela
#     metade recebe "408 Request Timeout"; conexões que não mandaram nada
#     (ou paradas entre requisições keep-alive) são fechadas em silêncio. Cada thread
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
        .set SYS_SENDMSG,       46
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
        #   [rsp + KEEP_OFF]    1 se a resposta em envio mantém a conexão aberta
        #   [rsp + MSG_OFF]     struct msghdr do sendmsg (56 bytes)
        #   [rsp + IOV_OFF]     struct iovec[2]: [0] = cabeçalhos, [1] = corpo
        #   [rsp + EVENTS_OFF]  vetor de eventos do epoll_wait
        #   [rsp + BUF_OFF]     buffer de leitura
        .set LIST_HEAD,      12
        .set LIST_TAIL,      16
        .set NOW_OFF,        24
        .set KEEP_OFF,       40
        .set MSG_OFF,        48
        .set MSG_IOV,        MSG_OFF + 16     # msghdr.msg_iov
        .set MSG_IOVLEN,     MSG_OFF + 24     # msghdr.msg_iovlen
        .set IOV_OFF,        104
        .set EVENTS_OFF,     136
        .set BUF_OFF,        EVENTS_OFF + MAX_EVENTS * EVENT_SIZE
        .set FRAME_SIZE,     BUF_OFF + BUF_SIZE

        # Estado por conexão, indexado pelo número do fd (64 bytes cada):
        .set MAX_FDS,        1048576
        .set STATE_SHIFT,    6            # log2 do tamanho de cada entrada
        .set ST_WINDOW,      0    # últimos 8 bytes recebidos, em minúsculas (janela deslizante)
        .set ST_WINDOW_HI,   8    # os 8 bytes anteriores a esses (a janela tem 16 no total)
        .set ST_METHOD,      16   # 4 primeiros bytes da requisição (o método), ou DRAINING
        .set ST_FLAGS,       20   # F_*: o que já vimos nos cabeçalhos desta requisição
        .set ST_REMAIN,      24   # bytes de corpo (ou do chunk atual) que faltam chegar
        .set ST_PHASE,       32   # PH_*: em que parte da requisição estamos
        .set ST_DEADLINE,    36   # prazo: segundo (CLOCK_MONOTONIC) em que a conexão expira
        .set ST_NEXT,        40   # fd seguinte na lista de prazos da thread (-1 = fim)
        .set ST_PREV,        44   # fd anterior na lista (-1 = início)
        .set DRAINING,       -1       # já respondemos: só descartamos o que chegar

        .set F_LINE1,        1      # a primeira linha (método, caminho, versão) já terminou
        .set F_V10,          2      # HTTP/1.0: fecha, a menos que peça keep-alive
        .set F_VCONN,        4      # estamos no valor de um cabeçalho "Connection:"
        .set F_VLEN,         8      # estamos no valor de "Content-Length:"
        .set F_VTE,          16     # estamos no valor de "Transfer-Encoding:"
        .set F_CLOSE,        32     # "Connection: close"
        .set F_KA,           64     # "Connection: keep-alive"
        .set F_CL,           128    # tem "Content-Length"
        .set F_LENDIGIT,     256    # o Content-Length tem ao menos um dígito
        .set F_TE,           512    # tem "Transfer-Encoding"
        .set F_CHUNKED,      1024   # ...e ele é "chunked"
        .set F_T1,           2048   # a linha atual começa com "transfe"
        .set F_EXPECT,       4096   # tem "Expect:" (100-continue)
        .set F_BAD,          8192   # cabeçalho de corpo inválido: responde 400
        .set F_CHDIGIT,      16384  # o tamanho do chunk atual tem ao menos um dígito
        .set F_IN_VALUE,     F_VCONN | F_VLEN | F_VTE

        # Fases de uma requisição
        .set PH_HEADERS,     0    # lendo a primeira linha e os cabeçalhos
        .set PH_BODY,        1    # pulando ST_REMAIN bytes de corpo (Content-Length)
        .set PH_CH_SIZE,     2    # chunked: lendo o tamanho (hexadecimal) do chunk
        .set PH_CH_EXT,      3    # chunked: ignorando o resto da linha do tamanho
        .set PH_CH_DATA,     4    # chunked: pulando ST_REMAIN bytes do chunk
        .set PH_CH_DATA_END, 5    # chunked: o "\r\n" depois dos dados do chunk
        .set PH_TRAILERS,    6    # chunked: depois do chunk 0, até a linha em branco

        # Trechos procurados na janela, em minúsculas. O primeiro byte fica
        # na parte alta: a janela faz (janela << 8) | byte a cada byte lido.
        .set METHOD_HEAD,    0x68656164           # "head"
        .set END_OF_HEADERS, 0x0D0A0D0A           # "\r\n\r\n"
        .set W_CON,          0x0A636F6E           # "\ncon"      \ "\nconnection:"
        .set W_NECTION,      0x6E656374696F6E3A   # "nection:"  /
        .set W_CONTENT,      0x0A636F6E74656E74   # "\ncontent" \ "\ncontent-length:"
        .set W_LENGTH,       0x2D6C656E6774683A   # "-length:"  /
        .set W_TRANSFE,      0x0A7472616E736665   # "\ntransfe" \
        .set W_ANSFER_E,     0x616E736665722D65   # "ansfer-e"   } "\ntransfer-encoding:"
        .set W_NCODING,      0x6E636F64696E673A   # "ncoding:"  /
        .set W_EXPECT,       0x0A6578706563743A   # "\nexpect:"
        .set W_EP_ALIVE,     0x65702D616C697665   # "ep-alive"
        .set W_CLOSE,        0x636C6F7365000000   # "close", alinhado no topo
        .set W_CHUNKED,      0x6368756E6B656400   # "chunked", alinhado no topo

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

# Linha "Content-Length: N" para um corpo que fica entre dois rótulos,
# calculada em tempo de montagem. O corpo vem DEPOIS deste ponto, então o
# tamanho ainda não é conhecido aqui: o montador resolve as expressões abaixo
# no final. Como ".if" não funciona com valores ainda desconhecidos, são
# sempre 4 posições, com espaço no lugar dos zeros à esquerda (espaços extras
# após ":" são válidos). Comparações valem -1 (todos os bits) quando
# verdadeiras: servem de máscara.
        .macro CONTENT_LENGTH start, end
        .ascii "Content-Length: "
        .byte ' ' + ((\end - \start >= 1000) & ('0' - ' ' + (\end - \start) / 1000))
        .byte ' ' + ((\end - \start >= 100) & ('0' - ' ' + ((\end - \start) / 100) % 10))
        .byte ' ' + ((\end - \start >= 10) & ('0' - ' ' + ((\end - \start) / 10) % 10))
        .byte '0' + (\end - \start) % 10
        .ascii "\r\n"
        .endm

# Cabeçalhos da resposta, em duas versões: a que fecha a conexão e a que a
# mantém aberta. O corpo (HTML) é um só e vai junto no mesmo sendmsg.
        .macro HEADERS
        .ascii "HTTP/1.1 200 OK\r\n"
        .ascii "Content-Type: text/html; charset=utf-8\r\n"
        CONTENT_LENGTH body, body_end
        .endm

hdr_close:
        HEADERS
        .ascii "Connection: close\r\n"
        .ascii "\r\n"
hdr_close_end:

hdr_keep:
        HEADERS
        .ascii "Connection: keep-alive\r\n"
        .ascii "Keep-Alive: timeout="
        DECIMAL TIMEOUT
        .ascii "\r\n"
        .ascii "\r\n"
hdr_keep_end:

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
        .set BODY_LEN,       body_end - body
        .set HDR_CLOSE_LEN,  hdr_close_end - hdr_close
        .set HDR_KEEP_LEN,   hdr_keep_end - hdr_keep

        .if body_end - body >= 10000
        .error "HTML maior que 9999 bytes: estenda o calculo do Content-Length"
        .endif

# Resposta para quem não completa a requisição dentro do prazo
r408:
        .ascii "HTTP/1.1 408 Request Timeout\r\n"
        .ascii "Content-Type: text/html; charset=utf-8\r\n"
        CONTENT_LENGTH r408_body, r408_end
        .ascii "Connection: close\r\n"
        .ascii "\r\n"
r408_body:
        .ascii "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>408 Request Timeout</title></head>"
        .ascii "<body><h1>408 Request Timeout</h1><p>A requisi\303\247\303\243o n\303\243o chegou completa dentro do prazo.</p></body></html>\n"
r408_end:
        .set R408_HDR_LEN,   r408_body - r408     # o que um HEAD recebe
        .set R408_LEN,       r408_end - r408

# Resposta para corpo de requisição malformado
r400:
        .ascii "HTTP/1.1 400 Bad Request\r\n"
        .ascii "Content-Type: text/html; charset=utf-8\r\n"
        CONTENT_LENGTH r400_body, r400_end
        .ascii "Connection: close\r\n"
        .ascii "\r\n"
r400_body:
        .ascii "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>400 Bad Request</title></head>"
        .ascii "<body><h1>400 Bad Request</h1><p>Requisi\303\247\303\243o malformada.</p></body></html>\n"
r400_end:
        .set R400_HDR_LEN,   r400_body - r400     # o que um HEAD recebe
        .set R400_LEN,       r400_end - r400

# Resposta intermediária para "Expect: 100-continue": pode mandar o corpo
r100:
        .ascii "HTTP/1.1 100 Continue\r\n\r\n"
r100_end:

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

        # msghdr do sendmsg: tudo zero, menos msg_iov. O iovec[1] é sempre o
        # corpo; o iovec[0] e o msg_iovlen são preenchidos a cada resposta.
        xor     eax, eax
        mov     qword ptr [rsp + MSG_OFF], rax
        mov     qword ptr [rsp + MSG_OFF + 8], rax
        mov     qword ptr [rsp + MSG_OFF + 32], rax
        mov     qword ptr [rsp + MSG_OFF + 40], rax
        mov     qword ptr [rsp + MSG_OFF + 48], rax
        lea     rax, [rsp + IOV_OFF]
        mov     qword ptr [rsp + MSG_IOV], rax
        lea     rax, [rip + body]
        mov     qword ptr [rsp + IOV_OFF + 16], rax
        mov     qword ptr [rsp + IOV_OFF + 24], BODY_LEN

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
        inc     r10d                        # só vence DEPOIS do segundo do prazo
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
        # O relógio é em segundos inteiros: só fechamos quando o segundo do
        # prazo já passou, para nunca fechar antes de TIMEOUT (pode levar até
        # 1 s a mais).
        jge     event_loop                  # a mais antiga ainda está no prazo
        LIST_REMOVE

        # Requisição pela metade: responde 408. Sem nenhum byte recebido
        # (conexão ociosa, inclusive entre requisições keep-alive) ou já
        # respondida (DRAINING): só fecha.
        mov     r8d, dword ptr [rdi + ST_METHOD]
        test    r8d, r8d
        jz      expire_close
        cmp     r8d, DRAINING
        je      expire_close
        mov     dword ptr [rdi + ST_METHOD], DRAINING

        # sendto(client, r408, len, MSG_NOSIGNAL, NULL, 0); HEAD vai sem corpo
        mov     edx, R408_LEN
        cmp     r8d, METHOD_HEAD
        jne     1f
        mov     edx, R408_HDR_LEN
1:
        mov     eax, SYS_SENDTO
        mov     rdi, r13
        lea     rsi, [rip + r408]
        mov     r10d, MSG_NOSIGNAL
        xor     r8d, r8d
        xor     r9d, r9d
        syscall
        test    rax, rax
        js      expire_close

        # Como nas outras respostas com "Connection: close": shutdown e mais
        # um prazo para o cliente fechar (um close() agora, com o cliente
        # ainda enviando, viraria RST e ele poderia nem ver o 408). Se esse
        # prazo também estourar, a conexão volta aqui como DRAINING.
        mov     eax, SYS_SHUTDOWN
        mov     rdi, r13
        mov     esi, SHUT_WR
        syscall
        test    rax, rax
        js      expire_close
        STATE_PTR rdi, r13
        LIST_APPEND
        jmp     expire

expire_close:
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
        mov     qword ptr [rax + ST_WINDOW], 0
        mov     qword ptr [rax + ST_WINDOW_HI], 0
        mov     qword ptr [rax + ST_METHOD], 0      # método e flags
        mov     qword ptr [rax + ST_REMAIN], 0
        mov     dword ptr [rax + ST_PHASE], PH_HEADERS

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

        # Percorre os bytes recebidos. Registradores:
        #   r9  = byte atual           r10 = bytes restantes
        #   rsi:rdx = janela (16 últimos bytes; os 8 mais recentes em rdx)
        #   r8d = 4 primeiros bytes da requisição (método)
        #   ecx = flags F_*            rax, r11 = rascunho
        #   rdi = estado da conexão (fase e bytes de corpo ficam na memória)
        lea     r9, [rsp + BUF_OFF]
        mov     r10, rax
        mov     rdx, qword ptr [rdi + ST_WINDOW]
        mov     rsi, qword ptr [rdi + ST_WINDOW_HI]
        mov     ecx, dword ptr [rdi + ST_FLAGS]
scan:
        mov     eax, dword ptr [rdi + ST_PHASE]
        test    eax, eax
        jnz     body_phase

        # ================= cabeçalhos =================
        movzx   eax, byte ptr [r9]
        lea     r11d, [rax - 'A']           # maiúscula -> minúscula
        cmp     r11d, 'Z' - 'A'
        ja      1f
        or      al, 0x20
1:
        shld    rsi, rdx, 8                 # janela = (janela << 8) | byte
        shl     rdx, 8
        mov     dl, al

        test    r8d, 0xFF000000             # método: junta só os 4 primeiros bytes
        jnz     1f
        shl     r8d, 8
        mov     r8b, al
1:
        cmp     al, '\n'
        jne     in_line

        # ---- fim de uma linha ----
        test    ecx, F_VLEN                 # "Content-Length:" sem nenhum dígito
        jz      1f
        test    ecx, F_LENDIGIT
        jnz     1f
        or      ecx, F_BAD
1:
        and     ecx, ~(F_IN_VALUE | F_T1)
        test    ecx, F_LINE1
        jnz     1f
        # fim da primeira linha: a janela termina em "1.x\r\n"; x é a versão
        or      ecx, F_LINE1
        mov     r11, rdx
        shr     r11, 16
        cmp     r11b, '0'
        jne     1f
        or      ecx, F_V10
1:
        cmp     edx, END_OF_HEADERS
        jne     next_byte
        inc     r9
        dec     r10
        jmp     headers_done

in_line:
        test    ecx, F_IN_VALUE
        jz      header_name
        test    ecx, F_VCONN
        jnz     value_connection
        test    ecx, F_VLEN
        jnz     value_length

        # ---- valor de "Transfer-Encoding:": procura "chunked" ----
        mov     r11, rdx
        shl     r11, 8                      # só os 7 últimos bytes
        movabs  rax, W_CHUNKED
        cmp     r11, rax
        jne     next_byte
        or      ecx, F_CHUNKED
        jmp     next_byte

value_length:
        # ---- valor de "Content-Length:": acumula o número decimal ----
        cmp     al, ' '
        je      next_byte
        cmp     al, '\t'
        je      next_byte
        cmp     al, '\r'
        je      next_byte
        sub     eax, '0'
        cmp     eax, 9
        ja      header_bad                  # não é dígito
        cmp     byte ptr [rdi + ST_REMAIN + 7], 0
        jne     header_bad                  # número absurdo (estouraria 64 bits)
        mov     r11, qword ptr [rdi + ST_REMAIN]
        imul    r11, r11, 10
        add     r11, rax
        mov     qword ptr [rdi + ST_REMAIN], r11
        or      ecx, F_LENDIGIT
        jmp     next_byte

value_connection:
        # ---- valor de "Connection:": procura close / keep-alive ----
        mov     r11, rdx
        shl     r11, 24                     # só os 5 últimos bytes
        movabs  rax, W_CLOSE
        cmp     r11, rax
        jne     1f
        or      ecx, F_CLOSE
1:
        movabs  rax, W_EP_ALIVE
        cmp     rdx, rax
        jne     next_byte
        or      ecx, F_KA
        jmp     next_byte

header_name:
        # ---- nome de cabeçalho: só interessa ao chegar no ":" ----
        cmp     al, ':'
        jne     3f
        movabs  rax, W_NECTION              # "\nconnection:"
        cmp     rdx, rax
        jne     1f
        cmp     esi, W_CON
        jne     next_byte
        or      ecx, F_VCONN
        jmp     next_byte
1:
        movabs  rax, W_LENGTH               # "\ncontent-length:"
        cmp     rdx, rax
        jne     1f
        movabs  rax, W_CONTENT
        cmp     rsi, rax
        jne     next_byte
        test    ecx, F_CL                   # repetido: não dá para confiar
        jnz     header_bad
        or      ecx, F_CL | F_VLEN
        jmp     next_byte
1:
        movabs  rax, W_NCODING              # "\ntransfer-encoding:"
        cmp     rdx, rax
        jne     1f
        movabs  rax, W_ANSFER_E
        cmp     rsi, rax
        jne     next_byte
        test    ecx, F_T1
        jz      next_byte
        or      ecx, F_TE | F_VTE
        jmp     next_byte
1:
        movabs  rax, W_EXPECT               # "\nexpect:"
        cmp     rdx, rax
        jne     next_byte
        or      ecx, F_EXPECT
        jmp     next_byte
3:
        cmp     al, 'e'
        jne     next_byte
        movabs  rax, W_TRANSFE              # "\ntransfe": início de linha
        cmp     rdx, rax
        jne     next_byte
        or      ecx, F_T1
        jmp     next_byte

header_bad:
        or      ecx, F_BAD

next_byte:
        inc     r9
        dec     r10
scan_check:
        test    r10, r10
        jnz     scan
save_state:
        # acabaram os bytes: guarda o estado e espera o resto
        mov     qword ptr [rdi + ST_WINDOW], rdx
        mov     qword ptr [rdi + ST_WINDOW_HI], rsi
        mov     dword ptr [rdi + ST_METHOD], r8d
        mov     dword ptr [rdi + ST_FLAGS], ecx
        cmp     dword ptr [rdi + ST_PHASE], PH_HEADERS
        je      event_done
        # no meio do corpo: chegaram dados, então renova o prazo
        LIST_REMOVE
        LIST_APPEND
        jmp     event_done

# ---- fim dos cabeçalhos: tem corpo? (r9/r10 já apontam para depois deles) ----
headers_done:
        test    ecx, F_BAD
        jnz     bad_request
        test    ecx, F_TE
        jz      1f
        # Transfer-Encoding: só sabemos ler "chunked", e sem Content-Length junto
        test    ecx, F_CL
        jnz     bad_request
        test    ecx, F_CHUNKED
        jz      bad_request
        mov     dword ptr [rdi + ST_PHASE], PH_CH_SIZE
        jmp     2f
1:
        cmp     qword ptr [rdi + ST_REMAIN], 0
        je      request_complete            # sem corpo
        mov     dword ptr [rdi + ST_PHASE], PH_BODY
2:
        # "Expect: 100-continue": o cliente espera o aval antes de mandar o
        # corpo. Só respondemos se o corpo ainda não começou a chegar.
        test    ecx, F_EXPECT
        jz      scan_check
        test    ecx, F_V10
        jnz     scan_check
        test    r10, r10
        jnz     scan_check
        # sendto(client, r100, len, MSG_NOSIGNAL, NULL, 0) usa todos os
        # registradores do scan: guarda na pilha e restaura.
        push    rdi
        push    rsi
        push    rdx
        push    rcx
        push    r8
        push    r9
        push    r10
        mov     eax, SYS_SENDTO
        mov     rdi, r13
        lea     rsi, [rip + r100]
        mov     edx, r100_end - r100
        mov     r10d, MSG_NOSIGNAL
        xor     r8d, r8d
        xor     r9d, r9d
        syscall
        pop     r10
        pop     r9
        pop     r8
        pop     rcx
        pop     rdx
        pop     rsi
        pop     rdi
        jmp     scan_check

# ================= corpo =================
body_phase:
        cmp     eax, PH_BODY
        je      skip_bytes
        cmp     eax, PH_CH_DATA
        je      skip_bytes
        movzx   r11d, byte ptr [r9]
        cmp     eax, PH_TRAILERS
        je      ph_trailers
        cmp     eax, PH_CH_EXT
        je      ph_ch_ext
        cmp     eax, PH_CH_DATA_END
        je      ph_ch_data_end

        # ---- PH_CH_SIZE: tamanho do chunk, em hexadecimal ----
        cmp     r11b, '\n'
        je      ch_size_done
        cmp     r11b, ';'                   # extensão do chunk: ignora até o fim da linha
        jne     1f
        mov     dword ptr [rdi + ST_PHASE], PH_CH_EXT
        jmp     next_byte
1:
        cmp     r11b, '\r'
        je      next_byte
        cmp     r11b, ' '
        je      next_byte
        cmp     r11b, '\t'
        je      next_byte
        mov     eax, r11d
        sub     eax, '0'
        cmp     eax, 9
        jbe     2f
        mov     eax, r11d
        or      eax, 0x20
        sub     eax, 'a'
        cmp     eax, 5
        ja      bad_request                 # não é dígito hexadecimal
        add     eax, 10
2:
        cmp     byte ptr [rdi + ST_REMAIN + 7], 0x0F
        ja      bad_request                 # estouraria 64 bits
        mov     r11, qword ptr [rdi + ST_REMAIN]
        shl     r11, 4
        or      r11, rax
        mov     qword ptr [rdi + ST_REMAIN], r11
        or      ecx, F_CHDIGIT
        jmp     next_byte

ph_ch_ext:
        cmp     r11b, '\n'
        jne     next_byte
ch_size_done:
        test    ecx, F_CHDIGIT
        jz      bad_request                 # linha de tamanho sem número
        and     ecx, ~F_CHDIGIT
        cmp     qword ptr [rdi + ST_REMAIN], 0
        je      1f
        mov     dword ptr [rdi + ST_PHASE], PH_CH_DATA
        jmp     next_byte
1:
        # chunk de tamanho 0: fim do corpo. Faltam os "trailers" (cabeçalhos
        # finais, quase sempre nenhum) e a linha em branco: procuramos o
        # "\r\n\r\n" com a mesma janela, já contando o "\r\n" desta linha.
        mov     dword ptr [rdi + ST_PHASE], PH_TRAILERS
        mov     edx, 0x0D0A
        jmp     next_byte

ph_ch_data_end:
        cmp     r11b, '\r'
        je      next_byte
        cmp     r11b, '\n'
        jne     bad_request
        mov     dword ptr [rdi + ST_PHASE], PH_CH_SIZE     # ST_REMAIN já é 0
        jmp     next_byte

ph_trailers:
        shl     rdx, 8
        mov     dl, r11b
        cmp     edx, END_OF_HEADERS
        jne     next_byte
        inc     r9
        dec     r10
        mov     dword ptr [rdi + ST_PHASE], PH_HEADERS
        jmp     request_complete

skip_bytes:
        # pula de uma vez min(ST_REMAIN, bytes restantes no buffer)
        mov     rax, qword ptr [rdi + ST_REMAIN]
        cmp     rax, r10
        cmova   rax, r10
        add     r9, rax
        sub     r10, rax
        sub     qword ptr [rdi + ST_REMAIN], rax
        jnz     save_state                  # ainda falta corpo: o buffer acabou
        cmp     dword ptr [rdi + ST_PHASE], PH_BODY
        je      1f
        mov     dword ptr [rdi + ST_PHASE], PH_CH_DATA_END
        jmp     scan_check
1:
        mov     dword ptr [rdi + ST_PHASE], PH_HEADERS
        # corpo completo: responde

# ---- requisição completa (r9/r10 já apontam para depois dela) ----
request_complete:
        # Mantém a conexão aberta? Sim, a menos que o cliente peça
        # "Connection: close" ou seja HTTP/1.0 sem "Connection: keep-alive".
        xor     eax, eax
        test    ecx, F_CLOSE
        jnz     3f
        test    ecx, F_V10
        jz      2f
        test    ecx, F_KA
        jz      3f
2:
        mov     eax, 1
3:
        mov     dword ptr [rsp + KEEP_OFF], eax

        # iovec[0] = cabeçalhos (versão keep-alive ou close)
        lea     rsi, [rip + hdr_close]
        mov     edx, HDR_CLOSE_LEN
        test    eax, eax
        jz      1f
        lea     rsi, [rip + hdr_keep]
        mov     edx, HDR_KEEP_LEN
1:
        mov     qword ptr [rsp + IOV_OFF], rsi
        mov     qword ptr [rsp + IOV_OFF + 8], rdx

        # HEAD recebe só os cabeçalhos (1 iovec); os demais, a página (2)
        mov     eax, 1
        cmp     r8d, METHOD_HEAD
        je      1f
        mov     eax, 2
        add     edx, BODY_LEN
1:
        mov     qword ptr [rsp + MSG_IOVLEN], rax
        mov     r8d, edx                    # r8 = total de bytes a enviar

        # sendmsg(client, &msghdr, MSG_NOSIGNAL)
        # A resposta é pequena e normalmente cabe inteira no buffer de envio.
        # Se não couber (cliente manda requisições sem ler as respostas),
        # o envio vem parcial ou falha: fechamos a conexão.
        mov     eax, SYS_SENDMSG
        mov     rdi, r13
        lea     rsi, [rsp + MSG_OFF]
        mov     edx, MSG_NOSIGNAL
        syscall
        cmp     rax, r8
        jne     close_client

        STATE_PTR rdi, r13
        cmp     dword ptr [rsp + KEEP_OFF], 0
        je      finish

        # ---- keep-alive: zera o estado, renova o prazo e segue lendo ----
        # (se vieram mais requisições neste mesmo pacote, já são tratadas)
        mov     qword ptr [rdi + ST_WINDOW], 0
        mov     qword ptr [rdi + ST_WINDOW_HI], 0
        mov     qword ptr [rdi + ST_METHOD], 0      # método e flags
        mov     qword ptr [rdi + ST_REMAIN], 0
        LIST_REMOVE
        LIST_APPEND
        xor     edx, edx
        xor     esi, esi
        xor     r8d, r8d
        xor     ecx, ecx
        jmp     scan_check

# ---- corpo malformado: 400 e fecha (não dá para achar a próxima requisição) ----
bad_request:
        # sendto(client, r400, len, MSG_NOSIGNAL, NULL, 0); HEAD vai sem corpo
        mov     edx, R400_LEN
        cmp     r8d, METHOD_HEAD
        jne     1f
        mov     edx, R400_HDR_LEN
1:
        mov     eax, SYS_SENDTO
        mov     rdi, r13
        lea     rsi, [rip + r400]
        mov     r10d, MSG_NOSIGNAL
        xor     r8d, r8d
        xor     r9d, r9d
        syscall
        test    rax, rax
        js      close_client
        STATE_PTR rdi, r13

finish:
        mov     dword ptr [rdi + ST_METHOD], DRAINING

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
