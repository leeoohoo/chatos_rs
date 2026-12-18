import type { DesignSource } from './types.js';

// Normalize both sides. Keep unknown words: they are often the most important
// part of a brief. Never let "app" match "happy" or "ai" match "tailwind".
const terms = new Map(Object.entries({
  组件库: 'component', 字体库: 'font', 调色板: 'palette', 科技: 'technology', 交互: 'interaction',
  开发者工具: 'developer tools', 开发工具: 'developer tools', 开发者: 'developer', 开发: 'developer',
  工具: 'tools', 落地页: 'landing', 首页: 'landing', 官网: 'website', 网站: 'website', 网页: 'web',
  插图: 'illustration', 插画: 'illustration', 作品集: 'portfolio', 案例: 'showcase',
  仪表盘: 'dashboard', 控制台: 'dashboard', 数据看板: 'dashboard', 后台: 'admin',
  电商: 'commerce', 电子商务: 'commerce', 无障碍: 'accessible', 产品: 'product', 设计: 'design',
  摄影: 'photography', 图片: 'photo', 照片: 'photo', 动效: 'motion', 动画: 'animation',
  配色: 'color', 色彩: 'color', 字体: 'font', 排版: 'typography', 组件: 'component',
  图标: 'icon', 品牌: 'branding', 移动端: 'mobile', 手机: 'mobile', 界面: 'ui',
  极简: 'minimal', 深色: 'dark', 沉浸式: 'immersive', 沉浸: 'immersive', 自然: 'nature',
  建筑: 'architecture', 叙事: 'storytelling', 社交: 'social', 奇幻: 'fantasy', 茶饮: 'tea',
  咖啡: 'coffee', 酒店: 'hotel', 旅行: 'travel', 教育: 'education', 企业: 'enterprise',
  websites: 'website', illustrations: 'illustration', components: 'component', fonts: 'font',
  brands: 'branding', brand: 'branding', photos: 'photo', ecommerce: 'commerce', icons: 'icon'
}));
const dictionary = new RegExp('(' + [...terms.keys()].filter(key => /\p{Script=Han}/u.test(key))
  .sort((a, b) => b.length - a.length).join('|') + ')', 'u');
const segment = new Intl.Segmenter('zh', { granularity: 'word' });
const generic = new Set('web website site design page landing illustration showcase app ui product tools component branding'.split(' '));

function words(value: string) {
  const result = new Set<string>();
  for (const part of value.normalize('NFKC').toLowerCase().match(/\p{Script=Han}+|(?:(?!\p{Script=Han})[\p{L}\p{N}])+/gu) ?? []) {
    const tokens = /\p{Script=Han}/u.test(part) && !terms.has(part)
      ? part.split(dictionary).flatMap(chunk => terms.has(chunk) ? [chunk] : Array.from(segment.segment(chunk), s => s.segment))
      : [part];
    for (const token of tokens) for (const term of (terms.get(token) ?? token).split(' ')) result.add(term);
  }
  return result;
}

export function queryTerms(query = '') {
  return [...words(query)];
}

export function matchSource(source: DesignSource, tokens: string[]) {
  const fields: [string, number, Set<string>][] = [
    ['title', 8, words(source.title)],
    ['tag', 7, words(source.tags.join(' '))],
    ['industry', 6, words(source.industries.join(' '))],
    ['domain', 4, words(new URL(source.url).hostname.replace(/^www\./, ''))],
    ['kind', 3, words(source.kind)],
    ['description', 2, words(source.description ?? '')]
  ];
  const reasons: string[] = [];
  const matched: string[] = [];
  const specific = tokens.filter(term => !generic.has(term));
  let score = 0;
  for (const token of tokens) {
    const field = fields.find(([, , terms]) => terms.has(token));
    if (!field) continue;
    matched.push(token);
    reasons.push(field[0] + ':' + token);
    score += field[1] + (generic.has(token) ? 0 : 12);
  }
  const missing = tokens.filter(term => !matched.includes(term));
  const main = specific.length ? specific : tokens;
  const covered = main.filter(term => matched.includes(term)).length;
  // Avoid recommending a generic category just because the subject is missing.
  const relevant = !tokens.length || covered >= Math.ceil(main.length * 0.6);
  if (relevant && source.origin !== 'builtin') score += 2;
  if (tokens.length && !missing.length) score += 10;
  return { score, reasons, matched, missing, relevant };
}
