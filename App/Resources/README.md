# 内置资源目录

本仓库**不包含**九号官方的固件包和主题包。需要 App 内置固件或主题时，请自行从官方 APK / Release 提取后放到本目录，并在本地构建：

- `mios-tft.bin`
- `Stock_TFT_2.5.15_FullAB_Rollback.bin`
- `xiaomi_os.ntm`（v1.6.5 置顶，包内标题「小米 HyperOS」）
- `eva_system01.ntm`（v1.6.5，包内标题「EVA 战术」）
- `bmw_id8.ntm`（v1.6.5，BMW iDrive 8 主题）
- `ktm_track_big.ntm`（v1.6.5，KTM 赛道主题）

对应 v1.6.5 校验值：`mios-tft.bin` 4,165,222 B / `7a0cba32…`，`xiaomi_os.ntm` 833,952 B / `73e8eac8…`，`eva_system01.ntm` 473,620 B / `e80ea5e6…`，`bmw_id8.ntm` 961,528 B / `ba476951…`，`ktm_track_big.ntm` 495,280 B / `422d723a…`。

这些文件已在 `.gitignore` 中忽略，不会被 `git add` 提交。也可以在 App 中直接「导入本地固件 / 本地主题」。