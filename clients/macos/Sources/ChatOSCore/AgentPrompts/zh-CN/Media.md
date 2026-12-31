# Media.Source

自包含 HTML、SVG 或 Mermaid 源码，不含 Markdown 围栏。网页仅支持内联样式、脚本和 data: 资源。

# Media.ImageRef

优先使用本轮插件截图返回的 chat_image_refs 引用原图。发送前检查文字清晰、面板完整、无遮挡或重影，异常时重新截图。

# Media.Path

所选项目内的相对路径。未选项目时仅限当前私聊工作目录。支持 PNG、JPEG、WebP、GIF、MP4、MOV、HTML、SVG 和 MMD。

# Media.ProjectSlot

多项目消息按顺序从 1 选择文件所属的项目。

# Media.Create

当图示比文字直观时主动展示。界面用截图，布局用 SVG，流程用 Mermaid，交互用离线 HTML，动态效果可用视频。仅提供以下来源中的一种（{{inputs}}），不传二进制或外部网址。用 chat_send_message 的 document_refs 发送返回的 document_ref。每条消息附件合计最多 {{limit}} MiB。

# Media.SingleInput

请只提供一种媒体来源，仅 path 可指定项目编号。

# Media.ImageFile

图片、视频请提供授权文件的相对路径或使用插件返回的截图引用。

# Media.FileError

无法读取媒体。核对项目编号、相对路径及权限，仅支持当前范围内不超过 {{limit}} MiB 的普通文件。

# Media.ImageExpired

截图引用已失效或格式不匹配，请重新截取图片。

# Media.InvalidFormat

媒体内容与格式或扩展名不符。网页请使用完整的自包含 HTML，图表请使用无围栏的 Mermaid 源码。

# Media.TooLarge

当前格式的附件不能超过 {{limit}} 字节。

# Media.Filename

请提供有效的附件名称。

# Media.Attach

在本轮 chat_send_message 的 document_refs 中附加该引用，仅可发送到当前会话。

# Media.CountLimit

本轮附件数量已达上限。

# Media.RunLimit

本轮媒体总量已达上限。

# Media.DraftError

无法保存媒体附件草稿。
