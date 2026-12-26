# 内置资源目录

本仓库**不包含**九号官方的固件包和主题包。需要 App 内置固件或主题时，请自行从官方 APK / Release 提取后放到本目录，并在本地构建：

- `mios-tft.bin`
- `Stock_TFT_2.5.15_FullAB_Rollback.bin`
- `xiaomi_os.ntm`（v1.7.0 置顶，包内标题「小米 HyperOS」，新增 SU7 Ultra 赛道测速弹射秒表）
- `eva_system01.ntm`（v1.6.5 起未变，包内标题「EVA 战术」）
- `bmw_id8.ntm`（v1.6.5 起未变，BMW iDrive 8 主题）
- `ktm_track_big.ntm`（v1.6.5 起未变，KTM 赛道主题）

对应 v1.7.0 校验值：`mios-tft.bin` 4,156,779 B / `3bf0d754…`（整包 MD5 `9afe587c…`），`xiaomi_os.ntm` 868,600 B / `6bfce2b6…`，`eva_system01.ntm` 473,620 B / `e80ea5e6…`，`bmw_id8.ntm` 961,528 B / `ba476951…`，`ktm_track_big.ntm` 495,280 B / `422d723a…`。

这些文件已在 `.gitignore` 中忽略，不会被 `git add` 提交。也可以在 App 中直接「导入本地固件 / 本地主题」。