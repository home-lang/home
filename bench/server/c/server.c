#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static const char RESPONSE[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Type: application/json\r\n"
    "Content-Length: 11\r\n"
    "Connection: close\r\n"
    "\r\n"
    "{\"ok\":true}";

int main(void) {
  signal(SIGPIPE, SIG_IGN);
  int port = 0;
  const char *env_port = getenv("PORT");
  if (env_port && env_port[0] != '\0') port = atoi(env_port);

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 1;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) return 1;
  if (listen(fd, 128) < 0) return 1;

  socklen_t len = sizeof(addr);
  if (getsockname(fd, (struct sockaddr *)&addr, &len) == 0) {
    printf("READY %d\n", ntohs(addr.sin_port));
    fflush(stdout);
  }

  char buf[1024];
  for (;;) {
    int cfd = accept(fd, NULL, NULL);
    if (cfd < 0) continue;
    (void)read(cfd, buf, sizeof(buf));
    (void)write(cfd, RESPONSE, sizeof(RESPONSE) - 1);
    close(cfd);
  }
}
