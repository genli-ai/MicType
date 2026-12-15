import Foundation

// 界面操作结果在悬浮窗上的那一句话。预算：中文 ≤ 24 字、英文 ≤ 50 字（UIAccessCopyTests 守着）。
// 都是计算属性：切换界面语言后立刻生效，不存快照。

enum UIAccessCopy {
    static var pressed: String { tr("已点击", "Clicked") }
    static var pressedBySimulatedClick: String { tr("已点击（模拟鼠标点击）", "Clicked (simulated mouse click)") }
    static var focused: String { tr("光标已放进输入框", "Cursor placed in the field") }
    static var filled: String { tr("已填入", "Filled in") }
    static var filledByPaste: String { tr("已粘贴填入", "Pasted into the field") }
    static var filledUnconfirmed: String { tr("已粘贴，但没能确认", "Pasted, but couldn't confirm it") }
    static var menuDone: String { tr("已执行菜单命令", "Menu command done") }
    static var shortcutDone: String { tr("已按下快捷键", "Shortcut sent") }

    static var screenChanged: String { tr("界面变了，请再说一次", "The screen changed. Please try again") }
    static var secureField: String { tr("不会往密码框里填字", "Won't type into a password field") }
    static var notTextField: String { tr("这里不能输入文字", "Can't type into this element") }
    static var pressFailed: String { tr("没能点到它", "Couldn't press it") }
    static var pressNoEffect: String { tr("点了，但页面没有反应", "Pressed, but the page didn't respond") }
    static var targetCovered: String { tr("目标被挡住了，没有点", "The target is covered, so nothing was clicked") }
    static var fillFailed: String { tr("没能填入文字", "Couldn't fill in the text") }
    static var focusFailed: String { tr("没能把光标放进输入框", "Couldn't put the cursor in the field") }
    static var menuNotFound: String { tr("菜单里没找到这一项", "Menu item not found") }
    static var menuDisabled: String { tr("这个菜单项现在不可用", "That menu item isn't available now") }
    static var menuIsSubmenu: String { tr("那是子菜单，不是命令", "That's a submenu, not a command") }
    static var menuFailed: String { tr("菜单命令没执行成功", "The menu command didn't run") }
    static var badShortcut: String { tr("听不懂这个快捷键", "Unrecognized shortcut") }
    static var shortcutFailed: String { tr("快捷键没发出去", "Couldn't send the shortcut") }
    static var notUIAction: String { tr("这一步不是界面操作", "Not a UI action") }

    /// 全部文案（单测查长度预算用）
    static var all: [String] {
        [pressed, pressedBySimulatedClick, focused, filled, filledByPaste, filledUnconfirmed, menuDone,
         shortcutDone, screenChanged, secureField, notTextField, pressFailed, pressNoEffect, targetCovered, fillFailed,
         focusFailed, menuNotFound, menuDisabled, menuIsSubmenu, menuFailed, badShortcut, shortcutFailed,
         notUIAction]
    }
}
