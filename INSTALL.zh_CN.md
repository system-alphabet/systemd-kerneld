# 安装 systemd-kerneld

[English](INSTALL.md) | 简体中文

本文介绍从源码进行系统级安装。若只想以非特权用户本地测试，请参阅
[README.zh_CN.md](README.zh_CN.md)。

## 依赖

`systemd-kerneld` 是 Linux 守护进程。随附的单元和套接字激活需要 systemd；
二进制也可以在没有 systemd 的系统上手动运行。

构建依赖：

- Zig **0.14.1**，通过仓库的安装脚本获取
- `make`
- `python3` 及 `venv` 模块，用于 `make setup`
- `xsltproc` 和 DocBook XSL 样式表，用于构建手册页

`varlinkctl` 是可选项，便于检查 varlink 接口。DocBook 工具在不同发行版中的包名
不同；请安装提供 `xsltproc` 和 DocBook XSL 样式表的软件包。

## 构建与安装

在仓库根目录执行：

```sh
make setup
make
./.zig-toolchain/ziglang/zig build test
./.zig-toolchain/ziglang/zig build integration
make -C man
sudo make install
```

`make install` 会在需要时构建二进制和手册页，并安装英文页面以及默认的简体中文页面。

默认安装位置：

| 路径 | 内容 |
| --- | --- |
| `/usr/lib/systemd/systemd-kerneld` | 守护进程 |
| `/usr/bin/kernelctl` | 命令行客户端 |
| `/usr/lib/systemd/system/systemd-kerneld.service` | service 单元 |
| `/usr/lib/systemd/system/systemd-kerneld.socket` | socket 单元 |
| `/etc/systemd/kerneld.conf` | 配置示例 |
| `/usr/share/man/man{1,5,8}` | 英文手册页及别名 |
| `/usr/share/man/zh_CN/man{1,5,8}` | 简体中文手册页及别名 |

`make install` 会用示例覆盖 `/etc/systemd/kerneld.conf`。重新安装或升级前请备份
本地修改。

使用随附的 service 单元启动时，守护进程的状态目录为
`/var/lib/systemd-kerneld`，由 systemd 创建和管理。

## 自定义路径与打包

可以覆盖安装路径：

```sh
make
make install DESTDIR="$pkgdir"
```

常用变量：

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `PREFIX` | `/usr` | 安装前缀 |
| `BINDIR` | `$(PREFIX)/bin` | `kernelctl` 位置 |
| `LIBDIR` | `$(PREFIX)/lib` | 守护进程和单元位置 |
| `UNITDIR` | `$(LIBDIR)/systemd/system` | systemd 单元目录 |
| `CONFDIR` | `/etc/systemd` | 配置目录 |
| `MANDIR` | `$(PREFIX)/share/man` | 手册页根目录 |
| `LANGUAGES` | `zh_CN` | 要安装的翻译手册页 |
| `DESTDIR` | 空 | 打包暂存根目录 |

随附的 `systemd-kerneld.service` 硬编码了
`ExecStart=/usr/lib/systemd/systemd-kerneld`。如果修改 `PREFIX` 或 `LIBDIR`，
请在安装前同步修改该行，或提供兼容的符号链接。仅使用 `DESTDIR` 不需要修改单元。

只安装英文手册页：

```sh
sudo make install LANGUAGES=
```

## 启用与启动

安装或更新单元后，重新加载 systemd，然后启用套接字激活：

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now systemd-kerneld.socket
kernelctl ping
kernelctl status
```

首次客户端连接会通过套接字启动 `systemd-kerneld.service`。如果不使用套接字激活，
也可以改为直接启动 service：

```sh
sudo systemctl disable --now systemd-kerneld.socket
sudo systemctl enable --now systemd-kerneld.service
```

两种模式二选一。推荐套接字激活，因为它只在客户端连接时启动守护进程。

## 验证安装

```sh
systemctl status systemd-kerneld.socket
systemctl status systemd-kerneld.service
journalctl -u systemd-kerneld.service -b
kernelctl health
varlinkctl introspect /run/systemd/io.systemd.Kernel
```

`varlinkctl introspect` 应列出完整的 `org.systemd.kerneld` 接口，包括标准的
`org.varlink.service` 方法。

安装后可以查看手册页：

```sh
man 1 kernelctl
man 5 kerneld.conf
man 8 systemd-kerneld
LANG=zh_CN.UTF-8 man 1 kernelctl
```

## 配置

守护进程在启动时读取 `/etc/systemd/kerneld.conf`。
`/etc/systemd/kerneld.conf.d/*.conf` 中的文件会在主文件之后按字典序合并。主文件或
drop-in 目录缺失不是错误。

配置仅用于报告，不会修改内核或引导加载程序。可用键参见 `kerneld.conf(5)`。
修改配置后重启服务：

```sh
sudo systemctl restart systemd-kerneld.service
```

`SYSTEMD_KERNELD_CONFIG` 可为测试和容器覆盖主配置路径，对应的 drop-in 目录为
`<path>.d`。

## 卸载

项目没有顶层 uninstall 目标。请先停止并禁用单元，然后删除已安装文件：

```sh
sudo systemctl disable --now systemd-kerneld.socket systemd-kerneld.service
sudo make -C man uninstall
sudo rm -f /usr/lib/systemd/systemd-kerneld
sudo rm -f /usr/bin/kernelctl
sudo rm -f /usr/lib/systemd/system/systemd-kerneld.service
sudo rm -f /usr/lib/systemd/system/systemd-kerneld.socket
sudo systemctl daemon-reload
```

配置和持久化状态会被有意保留：

```sh
# 仅在不再需要配置或历史记录时删除。
sudo rm -f /etc/systemd/kerneld.conf
sudo rm -rf /var/lib/systemd-kerneld
```

如果安装时使用了自定义 `PREFIX`、`LIBDIR` 或 `CONFDIR`，请相应调整上面的路径。

## 故障排查

### `kernelctl: Cannot reach systemd-kerneld`

检查套接字单元是否处于活动状态，以及服务是否启动失败：

```sh
systemctl status systemd-kerneld.socket
systemctl status systemd-kerneld.service
journalctl -u systemd-kerneld.service -b
```

如果使用私有守护进程，请将 `KERNELD_SOCKET` 设置为它的套接字路径。

### Permission denied

root 守护进程的套接字模式为 `0600`。无法连接时，`kernelctl` 通常会通过
`pkexec` 重新运行自身。如果没有可用的 polkit 代理，请以 root 运行命令，或传入
`--no-ask-password` 以在不尝试认证的情况下查看原始错误。

### Health 为 `WARNING`

warning 不是安装失败。它可能由内核污点、树外或未签名模块、内核日志中的警告或
可纠正硬件错误引起。可用以下命令查看：

```sh
kernelctl health
kernelctl health --json
```

### 找不到手册页

安装 DocBook 工具后重新安装手册页：

```sh
make -C man
sudo make -C man install
```

如果 `man` 找不到页面，请刷新手册页缓存（`sudo mandb`）或检查 `MANPATH`。
