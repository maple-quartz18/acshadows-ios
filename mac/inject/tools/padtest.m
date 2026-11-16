// 验证 ac_inject 的伪造 GCController：dlopen 注入库 + AC_PAD=1，读 controllers/current 并发 socket 命令
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <dlfcn.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int sock_send(const char *path, const char *cmd)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0) { close(fd); return -2; }
    write(fd, cmd, strlen(cmd));
    char buf[64] = {0};
    read(fd, buf, sizeof buf - 1);
    close(fd);
    return 0;
}

static int pressed(id ctl, NSString *key)
{
    id ext = [ctl extendedGamepad];
    if (!ext) { printf("no extendedGamepad\n"); return -1; }
    if ([key isEqualToString:@"a"]) return (int)[[ext buttonA] isPressed];
    if ([key isEqualToString:@"b"]) return (int)[[ext buttonB] isPressed];
    if ([key isEqualToString:@"down"]) return (int)[[[ext dpad] down] isPressed];
    return -2;
}

int main(int argc, char **argv)
{
    setenv("AC_PAD", "1", 1);
    setenv("AC_PIPELINE_CACHE", "0", 1);   // 只测手柄，不碰管线归档
    void *h = dlopen(argv[1], RTLD_NOW);
    if (!h) { printf("dlopen 失败: %s\n", dlerror()); return 1; }
    sleep(1);

    NSArray *cs = [GCController controllers];
    printf("controllers.count=%lu\n", (unsigned long)cs.count);
    if (cs.count) NSLog(@"class=%@", [[cs objectAtIndex:0] class]);
    id cur = [GCController current];
    NSLog(@"current=%@", cur);
    NSLog(@"vendor=%@ cat=%@", [cur vendorName], [cur productCategory]);

    const char *sock = getenv("AC_PAD_SOCK") ? getenv("AC_PAD_SOCK") : "/tmp/acpad.sock";
    printf("socket=%d\n", sock_send(sock, "press a"));
    printf("a.isPressed=%d\n", pressed(cur, @"a"));
    printf("socket=%d\n", sock_send(sock, "release a"));
    printf("a.isPressed=%d\n", pressed(cur, @"a"));
    printf("socket=%d\n", sock_send(sock, "press down"));
    printf("dpad.down=%d\n", pressed(cur, @"down"));
    printf("socket=%d\n", sock_send(sock, "release down"));
    printf("dpad.down=%d\n", pressed(cur, @"down"));

    // 再来一次 notifications 轮询，确认 5s 的通知没有崩
    sleep(5);
    NSArray *cs2 = [GCController controllers];
    printf("after5s controllers=%lu\n", (unsigned long)cs2.count);
    return 0;
}
