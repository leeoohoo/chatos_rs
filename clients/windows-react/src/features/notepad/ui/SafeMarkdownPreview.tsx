import ReactMarkdown, { defaultUrlTransform } from "react-markdown";
import remarkBreaks from "remark-breaks";
import remarkGfm from "remark-gfm";
import "./markdown.css";

interface SafeMarkdownPreviewProps {
  markdown: string;
}

function isSupportedImage(value: string): boolean {
  return value.length <= 700_000 && /^data:image\/(?:png|jpeg|webp|gif);base64,[A-Za-z0-9+/=]+$/u.test(value);
}

export function SafeMarkdownPreview({ markdown }: SafeMarkdownPreviewProps) {
  if (!markdown.trim()) {
    return <div className="notepad-preview-empty"><span aria-hidden="true">¶</span><p>开始输入 Markdown 后，可在这里预览。</p></div>;
  }
  return (
    <article aria-label="Markdown 预览" className="notepad-markdown">
      <ReactMarkdown
        remarkPlugins={[remarkGfm, remarkBreaks]}
        urlTransform={(url) => isSupportedImage(url) ? url : defaultUrlTransform(url)}
        components={{
          // Links remain text inside the desktop surface instead of navigating its WebView.
          a: ({ children, href }) => <span title={href}>{children}</span>,
          img: ({ src, alt }) => src && isSupportedImage(src)
            ? <img alt={alt ?? ""} src={src} />
            : <span>{alt || "图片"}</span>,
          h5: ({ children }) => <h4>{children}</h4>,
          h6: ({ children }) => <h4>{children}</h4>,
          table: ({ children }) => <div className="notepad-markdown__table"><table>{children}</table></div>,
        }}
      >
        {markdown}
      </ReactMarkdown>
    </article>
  );
}
