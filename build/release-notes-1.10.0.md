## 新

- **CPU 温度上胶囊**：`CPU 8% 33°`，过 80 转红。读的是 Windows 自己的 `Thermal Zone Information` 计数器，不装驱动、不要管理员，单次采样 0.25ms；关掉后胶囊宽度从 586 退回 556，不占位
- **「处理器与磁盘」第五张卡**：状态窗里新增温度、当前频率、磁盘读写，1 秒刷新。频率按 `% Processor Performance × Processor Frequency` 算，睿频时能到 3000MHz
- **清理从 3 档扩到 5 档**：在「清待机列表」之外补上「清低优先待机」`NtSetSystemInformation(0x50,5)` 与「清已修改页」`(0x50,3)`；按钮按杀伤力分两行，第一行只丢可再生的缓存页，第二行要写回磁盘或压缩缓存

## 这一轮的勘察

不是照着截图抄的，是进到两个软件的安装目录里翻出来的：

- **TrafficMonitor 1.8.6**（`I:\ProgramFiles\_Tools\TrafficMonitor`）：`config.ini` 里 13 个显示项（`item_order = 0..12`）、六个温度/流量阈值告警（`notify_tip` 段）、任务栏窗口与鼠标穿透开关；`language\Simplified_Chinese.ini` 的 `[menu]` 段暴露了插件管理、历史流量统计（线性/对数比例、一周第一天）、皮肤更换；`skins\` 下 13 套皮肤，新格式是 `skin.xml`；温度靠 `LibreHardwareMonitorLib.dll` 0.9.4 加内核驱动，必须管理员
- **Mem Reduct 3.5.2**（`I:\Program Files\Mem Reduct`，Henry++）：`Readme.txt` 写明用未公开的 Native API 清 system cache；`History.txt` 逐版本记下它加过的区域（v1.1 工作集与页列表、v3.0.187 不带优先级的待机列表、v3.3 合并内存列表、v3.5 注册表缓存与 mitigations、v3.5.2 已修改文件缓存），合起来 6 类
- 顺带确认了 `SystemPages = 0`（系统自动）——它界面上那个 "System working set 316MB 上限" 是系统自动算出来的，不是它写进去的。所以这里继续不伪造这个上限

## 不照抄的地方

- **温度不装驱动**：LHM 在非管理员下能加载、能读负载，但所有温度传感器的 Value 都是 null；WMI 的 `MSAcpi_ThermalZoneTemperature` 直接拒绝访问。改用性能计数器，普通账户可读
- **单位是 0.1 °C，不是开尔文×10**：按开尔文算会得到 `-239 °C` 这种一眼假的值。这一条踩过
- **不能用 `Get-Counter`**：它一次 1–1.4 秒，塞进 1 秒一拍的循环直接卡死；换常驻 `PerformanceCounter` 实例后 0.25ms
- **不做注册表缓存清理**：要碰 `SystemPages`、改完得重启，风险不对等，宁可这一档空着

## 未实测

「清低优先待机」与「清已修改页」的返回值与耗时还没在管理员下测到（两次 UAC 都没被点通过）。两档和已实测的「清待机列表」走同一个 `NtSetSystemInformation(0x50, mode)`，只有命令字不同（3 / 4 / 5），命令字定义来自 Mem Reduct 的 `History.txt` 与 Phnt 的 `SYSTEM_MEMORY_LIST_COMMAND`。第一次以管理员身份打开面板点一下就能看到真实结果，界面会把耗时直接写在提示里。