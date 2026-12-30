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
- 语音沿用当前 Agent 的模型和低推理强度。一次发言可能触发多次模型请求。主模型可以同时接话和安排临时查询或分析，也可以保持安静。收到工作进度时只更新状态，关键结果会合并后交给主模型判断。安全短句可提前播报，播放时最多预合成下一句。用户开口先暂停，确认有效插话后丢弃旧音频。文字聊天和执行任务的模型设置保持不变。通话中可查看本轮字幕，客户端不会将普通对话逐句写入聊天数据库或长期记忆。
- 文字私聊与语音共用本机 Memory Engine。开通话时面板显示可用记录数量，每轮普通问答重新读取引擎当前允许召回的资料，随本次通话上下文发给所选模型。最多参考 8 条整理过的事实或摘要、4 条通话摘要和 6 条文字节选，实际数量受模型上下文容量限制。聊天记录仍可查看，自动召回会遵守引擎的更正和遗忘结果。主动引用或明确要求查原消息仍可读到聊天记录。
- 同一账号、Agent、所选项目集合共用记忆。未选项目有独立分区。项目改名或调换顺序不影响接续。升级后按项目补入已有通话摘要，不批量导入之前的私聊原文。新的私聊文字和通话摘要会排队写入本机记忆，失败后可重试。隐藏的语音任务和命中敏感关键词的消息不会从该队列导入，关键词过滤无法识别所有隐私信息。已启用加密记忆同步时，这些记忆也按现有设置同步。
- 可以直接说「接着上次的英语课」。摘要只能用来了解之前的话题和进度。「你上一句说了什么」只回顾本次通话已播出的内容。记忆服务不可用时需要恢复服务后重试。
- 临时查询和辅助分析不生成任务卡，挂断时取消。可通过聊天记录和附件工具查原文。项目文件仅限通话选定的项目，插件只允许已授权的只读操作。私人笔记沿用账号和 Agent 的读写权限，持久写入需要用户明确要求，更新时校验原笔记版本。接触私人笔记后，本次通话限制向插件和其他任务传递资料。
- 挂断后，模型根据确认的发言和实际播完的内容总结话题、结论和待办。每通电话保存一条摘要，未播草稿和内部分析不写入摘要输入。空通话和未确认的识别结果不会生成摘要。长通话会分段归纳，保存失败时可在当前面板重试。切换所选项目会结束本次通话，摘要仍归入原项目范围。
- 正式委托沿用私聊调度、权限与工具审批流程。系统保留授权发言、相关目标、限制、证据和执行回执。工作一经受理，挂断后仍可继续，正式结果和附件由文字私聊交付。停止朗读只影响当前发言，取消执行以实际回执为准。部分敏感词、路径和数字需要核对，规则无法识别所有风险。
- 通话使用独立子进程，标准输入输出为单行 JSON。首条消息含协议版本 1、随机 nonce、模型目录、是否监听、可选参考 PCM 或已保存音色。子进程检查父进程、文件哈希和帧长度。输入为 16 kHz 单声道、参考与输出为 48 kHz 单声道，均为 Base64 编码的 Float32 小端 PCM。识别和播放分别按递增编号隔离，挂断销毁子进程。依赖及模型见 [第三方声明](notices/README.txt)。

## 通话调度

macOS 客户端默认使用 VoiceLiveDialogue。每次决策在读取设备记忆后取最新通话快照，固定指令和工具排序保持稳定，工作变化追加到消息尾部。临时查询最多并行两项，辅助分析一次一项，写操作串行。模型只收到已配对的完整调用及受理回执。后台工作按引用、版本和进度游标更新，已受理的正式委托由私聊继续跟踪。调试时可将应用偏好项 `chatos.voice.legacy` 设为布尔值 true，下一通电话使用旧流程。通话中途不切换调度器。

用户更正已委托的目标时，主对话用 `voice_control` 的 `revise` 指定原工作的引用、版本、新目标和本轮授权原话。未认领的请求可原子撤回。已经执行的请求需要核实原派发、项目、任务版本、取消结果和工具回执。确认后将原约束、证据和变更关系一起交给私聊。遇到多项执行、远端执行、未确认的工具副作用、任务抢先完成或版本变更时，系统不会自动派发替代任务。

笔记写入在通话内复用操作标识。丢失确认后，在权限和用户意图仍有效时使用原命令向 Host 取回回执。后续发言会中止未提交的重试。正式委托通过原通话、消息和派发记录恢复。播报过程中收到结果时，当前短句播完再由主对话接续。已播完的内容按助手发言写入记录，其余草稿和预合成音频不会被视作已播出。

## 开发验证

从仓库根目录运行。首次构建下载并校验固定版本的原生运行库。完整应用包包含子进程、运行库和模型清单，模型文件单独安装。

```sh
clients/macos/scripts/package-debug-app.sh
APP="$PWD/clients/macos/.build/debug/ChatOS.app"
export CHATOS_TEST_VOICE_BINARY="$APP/Contents/MacOS/chatos_voice_worker"
export CHATOS_TEST_VOICE_MODELS="$PWD/clients/macos/.build/debug/VoiceModels"
export CHATOS_TEST_VOICE_REFERENCE="/path/to/authorized-reference.wav"
(cd clients/macos && swift test --filter 'AgentVoiceTests|VoiceLiveDialogueTests|VoiceConversationTests|VoiceCallTests|PostgresAgentGroupChatStoreTests.testVoiceHistory|AgentGroupChatErrorPresentationTests')
python3 clients/voice_worker/smoke.py "$CHATOS_TEST_VOICE_BINARY" "$CHATOS_TEST_VOICE_MODELS" \
  "$CHATOS_TEST_VOICE_REFERENCE" /path/to/spoken-sentence.wav
```

设置 `CHATOS_TEST_PREPARE_AUDIO_GRAPH=1` 可以在支持回声消除的 Mac 上验证输入输出格式与启动失败重试，测试只准备音频引擎，不启动采集。最后一项测试需要 FFmpeg，验证语音起止、识别结果非空、合成打断以及再次合成。以上测试不会打开麦克风。真机验收还应在耳机和外放两种环境中核对回声、连续对话、静音、挂断、换设备、切换私聊及工具审批。

### 本机连续通话与缓存测试

在本机启动支持流式 Chat Completions 的推理服务，监听回环地址，模型别名为 `voice-test`。下例使用端口 50885。测试借用已有的 `deepseek_chat` 适配器发送 `stream_options.include_usage`，请求只发给本机服务。服务需返回 `prompt_tokens_details.cached_tokens`。若要测试冷启动，使用新的推理进程并启用提示缓存。

```sh
export CHATOS_LOCAL_AGENT_HOST_PATH="$PWD/target-shared/debug/chatos_local_agent_host"
export CHATOS_POSTGRES_HOME="$PWD/.build/desktop-postgres/18"
export CHATOS_POSTGRES_ROOT="$(mktemp -d)"
export CHATOS_TEST_VOICE_LLM_PORT=50885
export CHATOS_TEST_VOICE_LONG_CALL=1
export CHATOS_TEST_VOICE_ASR=1
(cd clients/macos && swift test --filter VoiceLocalInferenceTests)
```

沿用上面的 Worker 和模型目录环境变量。开启 `CHATOS_TEST_VOICE_ASR` 时，系统合成测试语音，再由 Worker 转写。关闭时直接提交测试文本。默认四轮，开启 `CHATOS_TEST_VOICE_LONG_CALL` 后运行二十轮并检查长通话摘要。日志中的 firstPCM 计时从识别文本提交到首段合成音频返回，未计入识别和扬声器播放。测试将合成完毕作为模拟播放回执。缓存复用比例按主对话的 cached 总和除以 input 总和计算，未统计摘要和辅助分析。实际效果取决于厂商、模型和缓存配置。
