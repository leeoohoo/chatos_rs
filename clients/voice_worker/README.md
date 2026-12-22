# ChatOS Agent 私聊语音

支持 macOS 14 及以上的 Apple Silicon 设备。使用 CPU 本地推理，运行应用无需 Python、FFmpeg 或单独部署服务。Agent 及工具仍按现有设置运行，可能使用网络。

## 使用

1. 打开与 Agent 的一对一私聊，点击「语音通话」→「开始通话」。首次使用时允许麦克风访问。停顿约 350 毫秒或点击「说完了」会结束一句，普通内容自动交给当前 Agent 的模型，部分指令会提示核对。
2. 在「设置」→「语音通话」里选择女声或男声，点击「试听」。默认使用 macOS 中文女声，也可以为某个 Agent 单独选择音色。修改从下一次通话起生效。
3. 想使用自定义音色时，点击「导入音频…」，选择本人或已获明确授权的 3 至 15 秒清晰单人录音。试听后点击「保存并使用」。切换内置音色会保留自定义音色，点击垃圾桶可将它删除。
4. 识别资源（约 72 MB）和克隆资源（约 762 MB）由应用按需准备并校验。只使用内置音色时不需要克隆资源。离线使用时，可将 [models.json](models.json) 所列文件平铺在 ChatOS.app 同级的 `VoiceModels/` 文件夹中。
5. 支持插话打断和点击「停止朗读」。回声消除不可用时，应用在播报期间自动暂停识别。离开私聊、锁屏、睡眠或切换音频设备会结束通话，已提交的后台任务继续执行。

## 数据和权限

- 当前设备的模型目录为 `~/Library/Application Support/ChatOSSwift/VoiceModels/v1`，按文件校验后原子替换。下载重试会跳过已校验的完整文件，未完成的单个文件需重新下载。
- 音频采集与播放由 Swift 客户端负责。通话声音和临时字幕不写入历史。保存音色后，能够还原声音信息的编解码器提示数据存于本机钥匙串，按环境和用户隔离，指定 Agent 的专属音色单独保存。原始录音不会由 ChatOS 另存，导入文件仍由用户管理。移除模型不会删除已保存的音色。
- 普通语音问答使用当前 Agent 的模型，每轮以低推理强度请求一次。首句完整且适合朗读时可提前播报。文字聊天和执行任务的模型设置保持不变。通话中可查看本轮字幕，客户端不会将普通对话逐句写入聊天数据库或长期记忆。
- 文字私聊与语音共用本机 Memory Engine。开通话时面板显示可用记录数量，每轮普通问答重新读取引擎当前允许召回的资料，随本次通话上下文发给所选模型。最多参考 8 条整理过的事实或摘要、4 条通话摘要和 6 条文字节选，实际数量受模型上下文容量限制。聊天记录仍可查看，自动召回会遵守引擎的更正和遗忘结果。主动引用或明确要求查原消息仍可读到聊天记录。
- 同一账号、Agent、所选项目集合共用记忆。未选项目有独立分区。项目改名或调换顺序不影响接续。升级后按项目补入已有通话摘要，不批量导入之前的私聊原文。新的私聊文字和通话摘要会排队写入本机记忆，失败后可重试。隐藏的语音任务和命中敏感关键词的消息不会从该队列导入，关键词过滤无法识别所有隐私信息。已启用加密记忆同步时，这些记忆也按现有设置同步。
- 可以直接说「接着上次的英语课」。摘要只能用来了解之前的话题和进度。「你上一句说了什么」只回顾本次通话已播出的内容。记忆服务不可用时需要恢复服务后重试。
- 追问或改口引用前一项后台任务时，本机随新任务保存最多 400 个字符的任务上下文，供挂断或重启后继续处理。普通闲聊片段只在通话期间用于理解指代，不写入该字段。
- 挂断后，模型根据已提交的本次通话内容总结话题、结论和待办，私聊里只保存一条摘要。空通话和未确认的识别结果不会生成摘要。长通话会分段归纳，保存失败时可在当前面板重试。切换所选项目会结束本次通话，摘要仍归入原项目范围。
- 涉及项目、实时查询或操作时，仍走原有 Agent 调度、权限与工具审批流程。为执行和恢复任务，系统保留对应的任务请求、回复和执行记录。通话期间的任务问答不会逐条展示在聊天历史中，附件、审批和挂断后送达的工作结果仍可查看。部分敏感词、路径和数字需要核对，规则无法识别所有风险。
- 通话使用独立子进程，标准输入输出为单行 JSON。首条消息含协议版本 1、随机 nonce、模型目录、是否监听、可选参考 PCM 或已保存音色。子进程检查父进程、文件哈希和帧长度。输入为 16 kHz 单声道、参考与输出为 48 kHz 单声道，均为 Base64 编码的 Float32 小端 PCM。识别和播放分别按递增编号隔离，挂断销毁子进程。依赖及模型见 [第三方声明](notices/README.txt)。

## 开发验证

从仓库根目录运行。首次构建下载并校验固定版本的原生运行库。完整应用包包含子进程、运行库和模型清单，模型文件单独安装。

```sh
clients/macos/scripts/package-debug-app.sh
APP="$PWD/clients/macos/.build/debug/ChatOS.app"
export CHATOS_TEST_VOICE_BINARY="$APP/Contents/MacOS/chatos_voice_worker"
export CHATOS_TEST_VOICE_MODELS="$PWD/clients/macos/.build/debug/VoiceModels"
export CHATOS_TEST_VOICE_REFERENCE="/path/to/authorized-reference.wav"
(cd clients/macos && swift test --filter 'AgentVoiceTests|VoiceConversationTests|VoiceCallTests|PostgresAgentGroupChatStoreTests.testVoiceHistory|AgentGroupChatErrorPresentationTests')
python3 clients/voice_worker/smoke.py "$CHATOS_TEST_VOICE_BINARY" "$CHATOS_TEST_VOICE_MODELS" \
  "$CHATOS_TEST_VOICE_REFERENCE" /path/to/spoken-sentence.wav
```

设置 `CHATOS_TEST_PREPARE_AUDIO_GRAPH=1` 可以在支持回声消除的 Mac 上验证输入输出格式与启动失败重试，测试只准备音频引擎，不启动采集。最后一项测试需要 FFmpeg，验证语音起止、识别结果非空、合成打断以及再次合成。以上测试不会打开麦克风。真机验收还应在耳机和外放两种环境中核对回声、连续对话、静音、挂断、换设备、切换私聊及工具审批。
