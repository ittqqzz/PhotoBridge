package main

import (
	"errors"
	"os/exec"
	"strings"
)

// Both scripts are constant. No file name is interpolated into AppleScript.
const chooseFolderScript = `try
    return POSIX path of (choose folder with prompt "请选择要同步到 iPhone 相册的文件夹")
on error number -128
    return ""
end try`

const confirmFolderScript = `try
    set choice to display dialog "所选文件夹内包含子文件夹，本次同步不会处理子文件夹，仅会同步第一层的图片。" with title "PhotoBridge · 确认同步范围" buttons {"拒绝", "同意"} default button "拒绝" cancel button "拒绝" with icon caution
    return button returned of choice
on error number -128
    return "拒绝"
end try`

var errCanceled = errors.New("已取消，本次未创建任务或同步照片")

type folderDialog func(string) (string, error)

func macDialog(script string) (string, error) {
	output, err := exec.Command("/usr/bin/osascript", "-e", script).Output()
	if err != nil {
		return "", errors.New("无法显示文件夹选择或确认窗口，本次同步已停止")
	}
	// Strip only osascript's final newline. Folder names can contain spaces.
	return strings.TrimSuffix(string(output), "\n"), nil
}
