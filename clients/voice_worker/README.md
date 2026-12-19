# ChatOS Agent 私聊语音

支持 macOS 14 及以上的 Apple Silicon 设备。使用 CPU 本地推理，运行应用无需 Python、FFmpeg 或单独部署服务。Agent 及工具仍按现有设置运行，可能使用网络。

## 使用

1. 打开人和 Agent 的一对一私聊，点击「语音通话」。安装中英识别包（约 72 MB）即可使用系统中文语音。
2. 若 ChatOS.app 同级目录中已有完整的 `VoiceModels/`，可点击「安装应用旁的离线包（识别与克隆）」。也可以在「音色与模型」中分包下载或选择文件夹导入。目录中的文件名与 [models.json](models.json) 一致，所有文件平铺。首次安装会校验大小和 SHA-256，重新安装可复用已验证的文件。
3. 如需自定义音色，安装本地音色克隆包（约 762 MB）。确认本人或已获授权后，导入 3 至 15 秒单人录音，或直接录制 3 至 12 秒。试听后选择「保存到当前 Agent」。可随时切回系统语音或删除已存音色。
4. 选择项目和确认模式，点击「开始通话」。麦克风授权在首次通话或录音时请求。识别会显示临时字幕，停顿约 560 毫秒或点击「说完了」结束一句。普通话为主，英文专有名词、数字和指令可能误识，首次使用建议勾选「每句话发送前都确认」。
5. 正常模式支持插话打断。回声较大时可勾选「播报时暂停识别」，设备不支持回声消除时自动采用此模式。点击「停止朗读」可手动打断。离开私聊、锁屏、睡眠或音频设备更改会结束通话，已提交的后台任务继续执行。

## 数据和权限

- 当前设备的模型目录为 `~/Library/Application Support/ChatOSSwift/VoiceModels/v1`，按文件校验后原子替换。下载重试会跳过已校验的完整文件，未完成的单个文件需重新下载。
- 音频采集与播放由 Swift 客户端负责。通话声音和临时字幕不写入历史。保存音色后，能够还原声音信息的编解码器提示数据存于本机钥匙串，按环境、用户和 Agent 分隔。原始录音不会由 ChatOS 另存，导入文件仍由用户管理。移除模型不会删除已保存的音色。
- 确认后的文字与正常私聊共用消息存储、项目作用域、模型和工具审批流程。客户端对部分敏感词、路径、数字等要求核对，该规则不保证识别所有风险。只播报当前通话发送的消息所对应的 Agent 回复。长回复可能简读，部分代码、链接和敏感内容改为提示查看聊天。完整内容保留在私聊中。
- 通话使用独立子进程，标准输入输出为单行 JSON。首条消息含协议版本 1、随机 nonce、模型目录、是否监听、可选参考 PCM 或已保存音色。子进程检查父进程、文件哈希和帧长度。输入为 16 kHz 单声道、参考与输出为 48 kHz 单声道，均为 Base64 编码的 Float32 小端 PCM。识别和播放分别按递增编号隔离，挂断销毁子进程。依赖及模型见 [第三方声明](notices/README.txt)。

## 开发验证

从仓库根目录运行。首次构建下载并校验固定版本的原生运行库。完整应用包包含子进程、运行库和模型清单，模型文件单独安装。

```sh
clients/macos/scripts/package-debug-app.sh
APP="$PWD/clients/macos/.build/debug/ChatOS.app"
export CHATOS_TEST_VOICE_BINARY="$APP/Contents/MacOS/chatos_voice_worker"
export CHATOS_TEST_VOICE_MODELS="$PWD/clients/macos/.build/debug/VoiceModels"
export CHATOS_TEST_VOICE_REFERENCE="/path/to/authorized-reference.wav"
(cd clients/macos && swift test --filter 'AgentVoiceTests|AgentGroupChatErrorPresentationTests')
python3 clients/voice_worker/smoke.py "$CHATOS_TEST_VOICE_BINARY" "$CHATOS_TEST_VOICE_MODELS" \
  "$CHATOS_TEST_VOICE_REFERENCE" /path/to/spoken-sentence.wav
```

最后一项测试需要 FFmpeg，验证语音起止、识别结果非空、合成打断以及再次合成。以上测试不会打开麦克风。真机验收还应在耳机和外放两种环境中核对回声、连续对话、静音、挂断、换设备、切换私聊及工具审批。
