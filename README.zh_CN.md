# systemd-kerneld

[English](README.md) | 简体中文

`systemd-kerneld` 是一个小型守护进程，负责 Linux 系统上的内核状态与生命周期问题；
`kernelctl` 是它的命令行客户端。两者都通过 `AF_UNIX` 套接字使用
[varlink](https://varlink.org/)；守护进程提供定期重新探测的缓存快照，CLI
的答案从不直接读取 `/proc` 或 `/boot`。

手册页位于 `man/`。系统级安装和服务设置请参阅
[INSTALL.zh_CN.md](INSTALL.zh_CN.md)。

## 工具链

需要 Zig **0.14.1**。仓库使用位于 `.zig-toolchain/ziglang/zig` 的固定工具链构建，
该目录未签入（见 `.gitignore`）。最简单的创建方式是 `make setup`（或
`./setup-zig.sh`），它会安装 Python 包 `ziglang==0.14.1`，并把其中的 `ziglang/`
目录复制到 `.zig-toolchain/`。也可以手动完成。固定依赖不支持 `PATH` 中更新的开发版
编译器。

- `yazap` 0.6.3：参数解析
- `ansi_term` 0.1.0：ANSI 样式
- `vendor/journalz`：内置在仍可针对 Zig 0.14 构建的最后一个修订版。当前 journalz
  发行版面向 Zig 0.16/0.17。唯一的本地改动是可选的 journal 套接字路径，使
  `KERNELD_RUN_ROOT` 也能重定向 journald。
- `vendor/zig-varlink`：因上游没有 Zig 0.14 发行版而内置；0.13 源码已适配 Zig
  0.14（`@typeInfo` 标签和指针大小枚举名）。`src/lib/ipc/generated/` 已签入，
  因此常规构建不会重新运行扫描器。

## 构建、测试与运行

```sh
./.zig-toolchain/ziglang/zig build
./.zig-toolchain/ziglang/zig build test          # 单元测试 + fixture 测试
./.zig-toolchain/ziglang/zig build integration   # 守护进程 + CLI 往返测试
./.zig-toolchain/ziglang/zig build generate      # 重新生成 varlink 绑定
```

构建产物位于 `zig-out/bin`。

使用 `man/Makefile` 构建并安装手册页。构建需要 `xsltproc` 和 DocBook XSL 样式表。
英文页面由 `man/*.xml` 构建，简体中文页面由 `man/zh_CN/*.xml` 构建。两者都会安装，
中文页面位于 `$(MANDIR)/zh_CN/man{1,5,8}`。顶层 `make install` 也会安装它们：

```sh
make -C man
make -C man install          # $(DESTDIR)$(PREFIX)/share/man，默认 /usr
```

设置 `LANGUAGES=` 可以仅构建英文页面，例如
`make -C man LANGUAGES= install`。安装中文页面后，可用
`LANG=zh_CN.UTF-8 man 1 kernelctl` 选择中文页。

以非特权用户针对私有套接字和状态目录运行：

```sh
mkdir -p /tmp/kd/state
./zig-out/bin/systemd-kerneld \
    --socket /tmp/kd/io.systemd.Kernel \
    --state-dir /tmp/kd/state \
    --interval 30

KERNELD_SOCKET=/tmp/kd/io.systemd.Kernel ./zig-out/bin/kernelctl status
KERNELD_SOCKET=/tmp/kd/io.systemd.Kernel ./zig-out/bin/kernelctl monitor
```

以 root 运行时，守护进程默认使用 `/run/systemd/io.systemd.Kernel`，在
`/run/systemd-kerneld/io.systemd.Kernel` 注册兼容符号链接，并把套接字链接到
`/run/varlink/registry/`。`conf/` 中的单元使用套接字激活（支持 `LISTEN_FDS`）、
`Type=notify` 和 60 秒看门狗。

探测支持为测试和容器覆盖根目录：`KERNELD_PROC_ROOT`、`KERNELD_SYS_ROOT`、
`KERNELD_BOOT_ROOT`、`KERNELD_EFIVARS_ROOT`、`KERNELD_RUN_ROOT`、
`KERNELD_DEV_ROOT`、`KERNELD_ROOT`，以及 `KERNELD_STATE_DIR`、`KERNELD_SOCKET`
和 `KERNELD_PROBE_INTERVAL_SEC`。

配置在启动时及收到 `SIGHUP`（`systemctl reload systemd-kerneld`）时从
`/etc/systemd/kerneld.conf` 读取；文件缺失不是错误，也绝不会被创建。
`make install` 会把示例安装为 `/etc/systemd/kerneld.conf`；可用 `CONFDIR=` 覆盖目录。
`/etc/systemd/kerneld.conf.d/*.conf` 中的 drop-in 会在主文件之后按字典序合并。
`SYSTEMD_KERNELD_CONFIG` 可为测试和容器覆盖主文件路径，其 drop-in 目录为 `<path>.d`。
当内核健康级别变为 `warning` 时，守护进程使用与内核更新通知相同的投递策略通知所有
被允许的用户；设置 `[Notify] HealthWarning=no` 可禁用此通知。

日志级别和日志目标在启动时按相同优先级解析：`--log-level`/`--log-target`，然后是
内核命令行上的 `systemd.log_level=`/`systemd.log_target=`，然后是
`SYSTEMD_LOG_LEVEL`/`SYSTEMD_LOG_TARGET`，然后是 `/etc/systemd/system.conf`
及其 `/etc/systemd/system.conf.d/*.conf` drop-in 中的
`[Manager] LogLevel=`/`LogTarget=`。可接受的目标为 `console`、
`console-prefixed`、`kmsg`、`journal`、`journal-or-kmsg`、`auto`
（默认：stderr 是终端时使用 console，否则使用 journal-or-kmsg）和 `null`。
控制台日志消息只包含消息本身，不带时间或级别前缀。stderr 是终端时，消息按严重程度
着色：debug 青色、info 粗体白色、warning 黄色、error 红色。`kernelctl monitor`
在 stdout 上使用相同规则，其中关键事件为粗体红色。`journal` 后端通过内置的
`journalz` 库写入。

## 命令一览

```text
kernelctl status              摘要卡片（默认命令）
kernelctl running             运行内核标识
kernelctl boot                启动目标标识与选择来源
kernelctl installed           已安装的内核镜像
kernelctl reboot              重启要求及原因
kernelctl health              健康级别、污点、最近事件
kernelctl security            安全状态
kernelctl capabilities        能力矩阵
kernelctl kexec               kexec 与 kdump 状态
kernelctl history [--limit N] 最近事件，最新在前
kernelctl boot-history        启动、崩溃、回退和重启记录
kernelctl monitor             流式输出 Monitor 事件，守护进程重启后重新连接
kernelctl list-modules        已加载内核模块及其诊断信息
kernelctl list-params         内核命令行和模块参数
kernelctl list-namespaces [--kind KIND]... [--pid PID]
                              内核命名空间及其进程
kernelctl join-namespaces --pid PID [--kind KIND]... -- COMMAND...
kernelctl notify [--user U] [--force]
kernelctl ping
```

除 `monitor` 外，每个命令都接受 `--json`（打印原始 varlink 响应）、`--plain`
（无颜色和表情符号）、`--no-color`（无颜色）、`--no-pager`（不启动分页器）、
`--no-ask-password`（绝不通过 polkit 运行）和 `--socket PATH`。`monitor` 始终流式输出事件。
在交互式终端上，命令输出会通过 `src/libpager` 中仿照 `systemctl` 实现的分页器：
`SYSTEMD_PAGER`/`PAGER` 选择分页器（为空或 `cat` 时禁用；只有设置
`SYSTEMD_PAGERSECURE` 时才会使用环境变量指定的分页器），并依次回退到 `pager`、
`less`、`more` 和内置复制器；`SYSTEMD_LESS` 和 `SYSTEMD_LESSCHARSET` 调整 `less`。
`monitor` 和 `join-namespaces` 不经过分页器。stdout 不是 TTY 或
设置了 `NO_COLOR` 时也会禁用颜色；`--plain` 和 `TERM=dumb` 会禁用表情符号。
样式集中实现在 `src/lib/style.zig`。

`varlinkctl introspect /run/systemd/io.systemd.Kernel` 可用，并会列出完整接口，
包括标准的 `org.varlink.service` 方法。
`varlinkctl call ... org.systemd.kerneld.GetState '{}'` 是实用的调试手段。

## 检测错误

每个探测失败都会报告为 `DetectionError`，原因之一为：`not_supported`、
`permission_denied`、`not_applicable_in_environment`、`data_absent`、
`bootloader_unrecognized`、`capability_absent`、`container_restricted`、
`virtualization_restricted`、`probe_failed` 或 `data_inconsistent`。
`kernelctl status` 会将其列为检测说明；任何输出路径都不会单独输出 `Unknown`。

当 EFI loader 变量和 `loader.conf` 无法识别启动目标时，目标会报告为运行内核，
来源为 `unrecognized`，并附带 `bootloader_unrecognized` 错误，而不是猜测其他条目。

## 持久化

状态保存在守护进程的状态目录中（在 systemd 下为 `/var/lib/systemd-kerneld`）：

- `history.jsonl`：仅追加的事件日志
- `boot.json`：上次启动结果、崩溃标志、启动次数
- `notify.json`：通知去重状态

## 测试与已知偏差

当前检查：单元测试和 fixture 测试（`zig build test`）以及一个端到端集成测试
（`zig build integration`）。集成测试在私有套接字上启动守护进程，检查 `Ping`、
`GetState` JSON、纯文本输出、启动历史和 monitor 流；单元测试覆盖彩色状态卡片。
`varlinkctl introspect` 和 `varlinkctl call` 也已针对运行中的守护进程验证。

对原始实现约定的偏离：

1. 固定工具链为 Zig 0.14.1，而不是 0.15 时代编译器。目标曾被指定为
   “0.14/0.15 时代稳定版”；固定依赖和内置 zig-varlink 在 0.14.1 上稳定。
2. zig-varlink 是内置并打补丁的，而不是 libvarlink。接口、帧格式和
   `org.varlink.service` 行为可互操作，并已用 `varlinkctl` 验证。
3. 样式使用 `ansi_term`（约定允许 `uni` 或 `ansi-term`）；未内置 `uni`。
4. 对 `/boot`、`/usr/lib/modules` 和 efivarfs 的 inotify 监视只会缩短到下次
   刷新的等待时间（250 ms 去抖）。周期性定时器（默认 30 秒）仍作为丢失事件、
   队列溢出和绕过 VFS 的固件写入的后备机制，因此请求仍不会同步读取这些目录树。
5. varlink `NotifyUsers` 方法没有 `force` 字段（接口形状完全按要求保留）。
   `kernelctl notify --force` 发送空消息，守护进程将其视为“强制使用标准模板并
   跳过去重”。非空自定义消息也会绕过去重，因为它无法表示在持久化通知元组中。
6. `KernelState` 携带必需的 `policy_violations` 字段，由 `kerneld.conf` 的
   `[Require]` 和 `[Taint]` 小节生成。
7. 此环境中没有可用的 systemd/root/EFI 主机，因此特权套接字注册、向真实会话发送
   wall 消息、引导加载程序变量和 pstore 行为由 fixture 和单元测试覆盖，而不是在
   真实硬件上验证。wall 测试使用合成记录来验证 utmp 解析、按收件人投递以及所有 TTY
   回退。
8. 原始约定规定守护进程从不输出颜色。后续要求使守护进程的控制台日志目标在 stderr
   是 TTY 时按严重程度着色，因此该规则适用于 `kernelctl` 输出，也适用于通过共享
   `src/lib/style.zig` 策略输出的守护进程控制台日志。

## 参与贡献

欢迎贡献。提交更改前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 和
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。

## 许可证

`systemd-kerneld` 使用 GNU 通用公共许可证第 2 版或更高版本
（`GPL-2.0-or-later`）。参见 [LICENSE](LICENSE)。
