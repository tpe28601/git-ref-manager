# Git Ref Manager

同一個專案有好幾份 clone 時，只要其中一份 fetch 過，就能離線同步到其他幾份，連同 Submodule 一起處理。

[文件](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager) · [下載最新版](https://github.com/tpe28601/git-ref-manager/releases/latest) · [CHANGELOG](CHANGELOG.md)

![Git Ref Manager 主畫面](https://tpe28601.github.io/Dev-Toolbox/shots/git-ref-manager/sync-1.png)

## 功能

- **本地同步**：把 A 的 `origin/*` 離線同步到一個或多個 B，執行前先預覽。
- **Fetch**：讓一份或兩份 clone 各自連線 fetch origin。
- **Worktree**：在新資料夾簽出新分支，建立前先檢查。
- **Auto 模式**：不需要互動，適合排程和腳本。

只更新 Git ref 和必要的 commit 物件：不 push、不 reset、不 checkout，也不刪除目的端多出來的 ref。

## 需求

- Windows 10 或 11，Windows PowerShell 5.1 或 PowerShell 7 以上。
- [Git for Windows](https://git-scm.com/download/win)。
- 不需要系統管理員權限。

## 安裝與更新

- **透過 [Dev-Toolbox Hub](https://github.com/tpe28601/Dev-Toolbox)**：在「管理工具」安裝，更新也由 Hub 管理。
- **單獨使用**：到 [Releases](https://github.com/tpe28601/git-ref-manager/releases/latest) 下載 ZIP，解壓後執行 `Run-Git-Ref-Manager-Web.bat`。有新版時頁首會出現下載圖示。

## 快速開始

1. 執行 `Run-Git-Ref-Manager-Web.bat`，瀏覽器會開啟網頁（預設 port 8756）。
2. 在「本地同步」填來源 A，新增一個或多個目的 B，預覽會自動出現。
3. 確認預覽後按「執行同步」。

命令列選單用 `Run-Git-Ref-Manager.bat`，腳本用 Auto 模式：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File Git-Ref-Manager.ps1 -Src C:\src\sample -Dst C:\src\sample_2 -Auto -Yes
```

第一次使用，建議先拿一份壞了也沒關係的 clone 測試。

## 文件

- [常用操作](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager#常用操作)、[設定說明](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager#設定說明)
- [CLI 與 Auto 模式](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager#cli)
- [已知限制](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager#已知限制)、[疑難排解](https://tpe28601.github.io/Dev-Toolbox/git-ref-manager#疑難排解)

## 資料存放位置

`%LOCALAPPDATA%\DevToolbox\git-ref-manager\`，包含設定檔和最近 100 筆紀錄。可以用環境變數 `DEVTOOLBOX_DATA` 或 `-DataDir` 換位置。

## 開發與測試

```powershell
Invoke-Pester -Path tests
```

## 授權

[MIT](LICENSE)。介面圖示來自 [Lucide](https://lucide.dev)（ISC 授權）。
