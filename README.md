# Servidor HTTP em Assembly x86-64

Servidor web "Hello, World!" escrito em Assembly x86-64 para Linux, **sem libc**: só syscalls diretas ao kernel.

- **epoll + threads**: cada thread (criada com `clone`) tem seu próprio event loop `epoll`; o socket de escuta é compartilhado com `EPOLLEXCLUSIVE`.
- **Sockets não bloqueantes**: conexões lentas ou ociosas não prendem threads.
- **Requisições fragmentadas**: o fim do cabeçalho (`\r\n\r\n`) é detectado mesmo quando chega em vários pacotes.
- **Corpo da requisição**: é lido e descartado, com `Content-Length` ou `Transfer-Encoding: chunked`; `Expect: 100-continue` recebe `100 Continue`, e corpo malformado recebe `400 Bad Request`.
- **Keep-alive**: a mesma conexão atende várias requisições em sequência (padrão no HTTP/1.1; no HTTP/1.0, com `Connection: keep-alive`), inclusive várias no mesmo pacote (pipelining).
- **Tempo limite**: os cabeçalhos de cada requisição precisam chegar em até 10 s (configurável), contados da conexão ou da resposta anterior, e durante o corpo o prazo é renovado a cada leitura; quem estoura o prazo com uma requisição pela metade recebe `408 Request Timeout`, e conexões que não enviaram nada são fechadas em silêncio.
- **Fechamento limpo**: ao encerrar uma conexão depois de responder, o servidor espera o cliente fechar a conexão, para a resposta não se perder num RST.
- **Sem fds, sem pânico**: se os file descriptors acabarem, as threads pausam o `accept` por 100 ms em vez de girar a 100% de CPU.
- **Hot reload** em desenvolvimento: recompila e reinicia ao salvar, e o navegador recarrega sozinho.

Binário final com cerca de 16 KB.

## Requisitos

Linux x86-64 com GNU binutils (`as` e `ld`). No Debian/Ubuntu: `sudo apt install binutils`.

## Compilar e rodar

```sh
./build.sh          # porta 80, 4 threads, timeout de 10 s
sudo ./server
```

Abra http://localhost/ no navegador.

Sem root, use uma porta acima de 1024:

```sh
PORT=8080 THREADS=8 TIMEOUT=30 ./build.sh
./server
```

Outra opção é permitir que o binário use portas baixas: `sudo setcap cap_net_bind_service=+ep ./server`.

## Desenvolvimento (hot reload)

```sh
./dev.sh            # porta 8080
```

Edite e salve o `server.s`:

- se compilar, o servidor é reiniciado e a aba do navegador recarrega sozinha;
- se não compilar, o erro aparece no terminal e a versão anterior continua no ar.

A build de desenvolvimento fica em `.dev/` e inclui um pequeno script de live reload no HTML. A build de produção (`./build.sh`) não inclui esse script.

## Limitações

- O corpo das requisições é descartado, e o prazo renovado a cada leitura permite que um cliente segure a conexão enviando o corpo aos poucos.
- Se o cliente enviar muitas requisições sem ler as respostas e o buffer de envio encher, a conexão é fechada.
- Responde a mesma página para qualquer método e caminho (`HEAD` recebe só os cabeçalhos).
