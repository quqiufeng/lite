# helper/units/ — 语音 / OCR 常驻守护的 systemd unit

三份文件是**仓库里的权威副本**，`%h` 说明符写路径（服务用户家目录，root → `/root`），
所以 121 / 123 / 本机通用，装到哪台就是哪台。

| 文件 | 守护 | socket | 二进制 | 路径来源 |
|---|---|---|---|---|
| `asrd.service` | SenseVoice 离线 + zipformer 流式 ASR | `/run/asrd.sock` | `$LITE_HOME/bin/asrd` | `getenv`（一堆 `Environment=`） |
| `ttsd.service` | Matcha zh-baker TTS | `/run/ttsd.sock` | `$LITE_HOME/bin/ttsd` | `getenv`（5 个 `TTSD_*`） |
| `ocrd.service` | PP-OCRv4 | `/run/ocrd.sock` | `$LITE_HOME/bin/ocrd` | **`argv`**（`ocrd.c` 不认环境变量） |

二进制怎么来：`./helper/build.sh`（产物落 `$LITE_HOME/{bin,lib}`）。
模型怎么来：`helper/scripts/{matcha_get,melo_get}.sh`、`§2` 的 OCR 下载。

## 装到「发布机器」（盒子）

装完 lite 之后 unit 还是空的——`release.sh` / `install.sh` **不碰 `/etc/systemd/system`**，
必须手动 scp 一份进去：

```bash
# 在开发机（仓库根）
B=root@192.168.1.123
scp helper/units/{asrd,ttsd,ocrd}.service $B:/etc/systemd/system/
ssh $B 'systemctl daemon-reload && systemctl enable --now asrd ttsd ocrd'

# 验收（等真就绪，别 sleep 糊弄；asrd 冷启 ~19s）
ssh $B 'systemctl is-active asrd ttsd ocrd; ss -lx | grep -E "asrd|ttsd|ocrd"'
```

`lite-serve` / `lite-setup`（8765 / 8080）**不在这里**：那两份由脚本生成，
跑 `sudo ./tools/serve_service.sh install` / `sudo ./tools/setup_service.sh install`，
快照见 `tools/units/`。区别在于它们要参数化 host/port/dir，而语音守护只吃路径。

## 换了 $LITE_HOME（比如先 `mv lite lite_bak` 再重装）

unit 里全是 `%h/.local/share/lite/...`，路径一变就得跟着改（或者装回原路径）。
症状是 `status` 里 `status=203/EXEC`（找不到可执行文件）。
`ocrd.service` 尤其容易被漏：`ExecStart` 里同时写了二进制和三个模型路径。

## 判「真自启」

```bash
systemctl is-enabled asrd ttsd ocrd            # 都得 enabled
ls -l /etc/systemd/system/multi-user.target.wants/{asrd,ttsd,ocrd}.service
sudo reboot && sleep 90 && systemctl is-active asrd ttsd ocrd
```

`is-active` 不算数（手工 start 也 active）；`enabled` 但缺 wants 软链 = 起不来；
`ocrd` 有 `ConditionPathExists`（模型不在就**静默跳过**，`status` 显示 condition failed）。
