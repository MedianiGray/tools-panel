# ToolsPanel · 工具面板

一个**零常驻**的磁贴式工具启动器。桌面上只有一个入口，点开是一屏分类清晰的图标网格，关掉就什么都不剩。

用 Windows 自带的 PowerShell 和 WPF 写成，不需要安装运行时、不需要管理员权限、不写注册表、不驻留后台。

![screenshot](screenshots/panel.png)

---

## 为什么会有这个东西

桌面整理软件（桌面助手、分区盒子一类）本质是在桌面上盖一层自己的窗口，图标位置记在它自己的数据库里。代价是：常驻内存、开机自启、改右键菜单、卸载后布局丢失。

而这个东西要解决的问题是「工具太多，桌面上摆不下，又不想藏进三层文件夹」。

所以换了个方向：**不做常驻层，做一个按需弹出的面板**。

- 不打开就不占内存
- 没有后台进程，没有服务，没有计划任务
- 卸载 = 删文件夹
- 配置是一个 JSON，不是藏在注册表里的私有数据库

---

## 特性

| | |
|---|---|
| **配置驱动** | 路径、分组、配色、尺寸、字体提示全在 `config.json` 里，改完立即生效 |
| **自动取图标** | 直接解析 `.lnk` 的目标程序，从 exe 里提取真实图标，不是占位图 |
| **自动归类** | 按子文件夹分组，组顺序和颜色由配置决定，没配置的自动追加 |
| **即时搜索** | 打开即聚焦输入框，输入即过滤，中英文、原名、简称都能命中 |
| **单击启动** | 不用双击；`Esc` 关闭；标题栏可拖动 |
| **自适应屏幕** | 窗口尺寸按工作区比例收敛，高分屏不会溢出 |

---

## 快速开始

### 1. 放好你的工具

在任意位置建一个根目录，每个子文件夹是一个分组：

```
Tools\
├── System\        ← 分组名会显示在面板上
│   ├── 7-Zip.lnk
│   └── Everything.lnk
├── Dev\
│   └── VS Code.lnk
└── Media\
    └── Audacity.lnk
```

支持的文件类型：`.lnk` `.url` `.ps1` `.exe`

### 2. 配置

把 `config.example.json` 复制成 `config.json`，改一行就够：

```json
"toolsRoot": "%USERPROFILE%\\Desktop\\Tools"
```

支持 `%USERPROFILE%`、`%APPDATA%` 这类环境变量，换机器不用改。

> 若不放 `config.json`，第一次运行会自动生成一份默认配置。

### 3. 启动

双击 `launch.vbs`（无控制台窗口）。

想放到桌面：右键 `launch.vbs` → 发送到 → 桌面快捷方式，再改个图标即可。

---

## 配置说明

### 顶层

| 字段 | 类型 | 说明 |
|---|---|---|
| `title` | string | 标题栏文字 |
| `toolsRoot` | string | 工具根目录，支持环境变量 |
| `hint` | string | 搜索框占位文字 |
| `footer` | string | 底部提示文字 |
| `extensions` | array | 识别哪些扩展名 |
| `hideEmpty` | bool | 空分组是否隐藏 |

### `window`

| 字段 | 说明 |
|---|---|
| `width` / `height` | 初始尺寸（DIP） |
| `cornerRadius` | 圆角半径 |
| `maxScreenRatio` | 最大占工作区比例，超出自动收缩 |

### `tile`

| 字段 | 说明 |
|---|---|
| `width` / `height` | 磁贴尺寸 |
| `icon` | 图标边长 |
| `radius` | 磁贴圆角 |

### `theme`

所有颜色都是 `#RRGGBB`，改这里可以整体换肤：

`background` `border` `card` `cardHover` `cardBorder` `cardBorderHover` `text` `muted` `faint` `input` `scrollbar` `accent` `danger`

### `groups`

```json
"groups": [
  { "name": "System", "color": "#4C8DFF" },
  { "name": "Dev",    "color": "#8C6BFF" }
]
```

`name` 必须与子文件夹名一致，`color` 是分组标题左侧色条的颜色。没写进这里的文件夹会自动排在后面，用 `theme.accent` 上色。

---

## 实现

```
panel.ps1    XAML 模板 + 逐项替换主题色 + 用代码动态生成分组与磁贴
launch.vbs   wscript 拉起 powershell，隐藏窗口，脚本结束进程即退出
```

几个关键点：

- **图标**：`WScript.Shell` 读 `.lnk` 的 `TargetPath`，`ExtractAssociatedIcon` 取 exe 图标，再 `CreateBitmapSourceFromHIcon` 转成 WPF 可用的位图。不经过临时文件。
- **显示名**：自动去掉 ` - 快捷方式` 和末尾的 `(说明)`，原全名留在悬停提示里。
- **搜索**：原始文件名和精简名拼在一起匹配，所以输 `HWiNFO` 和输 `硬件监控` 都能找到。
- **无边框窗口**：`AllowsTransparency` + 圆角 Border，标题区域绑 `DragMove()`。
- **诊断**：设置环境变量 `TP_DEBUG=1` 后运行，会在同目录生成 `panel.log`，逐段记录配置加载、XAML 解析、每组构建和显示的时间点。启动变慢或窗口不出来时先看这个文件。

## 性能

在 i5-8250U / 8GB / Win10 19045 上实测：

| 项 | 数值 |
|---|---|
| 从双击到出窗口 | 约 1.6 秒 |
| 窗口存在期间内存 | 约 150MB |
| 窗口关闭后 | 0（进程退出） |

冷启动偏慢是 PowerShell 加载 WPF 程序集的固有开销。换来的是零安装、零常驻——不打开就没有任何代价。

## 已知限制

- 仅 Windows（依赖 WPF 和 `WScript.Shell`）
- 需要 Windows PowerShell 5.1（系统自带）
- 冷启动 1.6 秒左右
- 没有全局热键：需要的话得挂一个常驻的小进程，那就违背了零常驻的初衷

## License

MIT © 2026 MedianiGray