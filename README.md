# 修复CarWithin在ios16.5上的兼容性问题
本仓库是 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) v1.0.8 的二次开发分支，在原项目基础上修复了ios16.5无法使用的兼容性问题并添加了自动连接功能。

作者：JohnWick2011
当前版本：1.6

我使用的是iPhone12promax，系统版本为ios16.5，通过巨魔安装使用，目前已可以正常使用，其他设备和ios系统尚未测试，欢迎大家的测试反馈。

 [下载地址](https://github.com/JohnWick2011/CarWithin-ios16fix/releases)

## 1.8 更新
- 修复之前版本输出选择浏览器时黑屏的问题，建议选择https地址。

## 1.7 更新
- 修复之前版本调整CarPlay图标大小无效的问题。

## 1.6 更新
- 修复ios16.5无法使用的兼容性问题，如果首次连接失败，请尝试在连接过程中断开并重新连接wifi即可解决，以后无需再次进行此操作。
- 如果仍然无法连接，请尝试在【设置-诊断与实验】中开启【0x4301不等待Bonjour】后重试。
- 添加了自动连接功能，每次打开app时，如果连接的wifi与预设相同，则自动连接carplay。
