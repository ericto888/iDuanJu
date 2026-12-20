/**
 * 牛牛视频（idj1 · type: "video"）
 *
 * 由 guoapp 版 niuniu 1.1.0 移植：
 * - 接口域名改为同站 HTTPS 443（App 只允许 80/443，原 baseUrl 的 :35620 会被宿主直接拒绝），
 *   AES-128-ECB + base64 的响应协议、/list /detail 参数全部保持原样；
 * - 18+ 分类封面修复：18+ 各线路的封面走的是各自的品牌图床（xjimg / hsck / ppcg / 91gc /
 *   hgai / mgsp / dle），原 manifest 只声明了接口主机，宿主会因「图片域名未授权」整片不显示。
 *   这里把图床域名全部写进 permissions.media，封面统一升到 https，并按图床补上 Referer；
 * - 播放线路只保留可直接播放的直链 m3u8/mp4：原插件的 token 解析服务全部是 IP:端口，
 *   App 的网络安全策略禁止脚本访问 IP 与非标准端口，这类线路在 idj1 里无法解析（详见 play()）。
 */

const BASE = 'https://nn.123xiangshang.com';
const UA = 'okhttp/4.9.3';
const PAGE_SIZE = 12;
const DETAIL_TTL_MS = 5 * 60 * 1000;
const CACHE_INDEX = 'd:_index';
const CACHE_PREFIX = 'd:';
const CACHE_MAX = 24;

const CATEGORIES = [
  { id: 'c1', name: '电影', type: '1', group: '影视' },
  { id: 'c2', name: '剧集', type: '2', group: '影视' },
  { id: 'c3', name: '综艺', type: '3', group: '影视' },
  { id: 'c4', name: '动漫', type: '4', group: '影视' },
  { id: 'c5', name: '短剧', type: '5', group: '影视' },
  { id: 'c11', name: '直播', type: '11', group: '直播' },
  { id: 'c10', name: '热舞', type: '10', group: '成人' },
  { id: 'c7', name: '传媒', type: '7', group: '成人' },
  { id: 'c8', name: '吃瓜', type: '8', group: '成人' },
  { id: 'c6', name: '福利', type: '6', group: '成人' },
  { id: 'c9', name: '午夜', type: '9', group: '成人' },
  { id: 'c12', name: 'AI短剧', type: '12', group: '成人' },
  { id: 'c13', name: '滴滴', type: '13', group: '成人' },
  { id: 'c14', name: '嗒嗒', type: '14', group: '成人' },
];

const LINE_NAMES = {
  bfzy: '暴风资源',
  tkzy: '天空资源',
  lzzy: '量子资源',
  kkzy: '豪华资源',
  ffzy: '菲菲资源',
  jszy: '极速资源',
  jyzy: '金鹰资源',
  snzy: '索尼资源',
  xj: '香蕉资源',
  '91gc': '午夜资源',
  thzy: '传媒资源',
  meiju: '热舞资源',
  djzy: '牛牛短剧',
  paopao: 'AI短剧',
  madou: '牛牛吃瓜',
  nnzy10: '牛牛吃瓜',
  nnzy9: '牛牛AI',
  leidian: '滴滴资源',
  dle: '牛牛视频',
  zbjx: '牛牛直播',
  newxc: '牛牛资源',
  xm3u8: '牛牛资源',
  xm: '牛牛资源',
  jm3u8: '人人资源',
  hm3u8: '人人资源',
  yunbo: '云播资源',
};

/** 18+ 各线路的品牌图床：需要按图片自身域名补 Referer，否则多数站点会 403。 */
const BRAND_IMAGE_DOMAINS = ['xjimg.com', 'hsck.com', 'ppcg.com', '91gc.com', 'hgai.com', 'mgsp.com', 'dle.com'];

function cleanText(value) {
  if (typeof value === 'number') return String(value);
  if (typeof value !== 'string') return '';
  return value.replace(/\s+/g, ' ').trim();
}

function encodeParam(value) {
  return encodeURIComponent(String(value));
}

function buildRelative(path, params) {
  const list = params || [];
  const query = list.map((pair) => encodeParam(pair[0]) + '=' + encodeParam(pair[1])).join('&');
  return '/' + path + (query === '' ? '' : '?' + query);
}

function decryptBody(relative, body) {
  const raw = String(body === undefined || body === null ? '' : body).trim();
  if (raw === '') throw host.error('E_PARSE', '牛牛视频接口返回空数据');
  if (raw.charAt(0) === '{' || raw.charAt(0) === '[') return raw;
  const key = relative.slice(0, 16).padEnd(16, '0');
  let plain;
  try {
    plain = host.crypto.aes({
      op: 'decrypt',
      mode: 'ecb',
      key: key,
      keyEncoding: 'utf8',
      data: raw,
      in: 'base64',
      out: 'utf8',
    });
  } catch (error) {
    throw host.error('E_PARSE', '牛牛视频接口数据解码失败');
  }
  return String(plain === undefined || plain === null ? '' : plain);
}

async function apiGet(path, params) {
  const relative = buildRelative(path, params);
  let response;
  try {
    response = await host.http.request({
      url: BASE + relative,
      method: 'GET',
      headers: { 'User-Agent': UA, Accept: 'application/json' },
      timeout: 15000,
      responseType: 'text',
    });
  } catch (error) {
    throw host.error('E_NETWORK', '牛牛视频请求失败，请检查网络后重试');
  }
  const status = Number(response && response.status);
  if (!(status >= 200 && status < 300)) {
    throw host.error('E_HTTP', '牛牛视频接口返回 HTTP ' + status);
  }
  let payload;
  try {
    payload = JSON.parse(decryptBody(relative, response.body));
  } catch (error) {
    if (error && error.code) throw error;
    throw host.error('E_PARSE', '牛牛视频接口返回内容无法解析');
  }
  if (!payload || typeof payload !== 'object') {
    throw host.error('E_PARSE', '牛牛视频接口返回内容无效');
  }
  if (Number(payload.status) !== 0) {
    throw host.error('E_PARSE', '牛牛视频接口返回：' + (cleanText(payload.msg) || '请求未完成'));
  }
  return payload.data;
}

// ---------- 本地详情缓存（插件私有 KV，TTL 5 分钟） ----------

function cacheRemember(key) {
  let index = [];
  try {
    const raw = host.storage.get(CACHE_INDEX);
    if (typeof raw === 'string' && raw !== '') index = JSON.parse(raw);
    if (!Array.isArray(index)) index = [];
  } catch (error) {
    index = [];
  }
  index = index.filter((item) => item !== key);
  index.push(key);
  while (index.length > CACHE_MAX) {
    const dying = index.shift();
    try {
      host.storage.remove(CACHE_PREFIX + dying);
    } catch (error) {
      // 清理失败不影响本次读取
    }
  }
  try {
    host.storage.set(CACHE_INDEX, JSON.stringify(index));
  } catch (error) {
    // 索引写不进去只是少了淘汰能力
  }
}

function cacheGet(key) {
  try {
    const raw = host.storage.get(CACHE_PREFIX + key);
    if (typeof raw !== 'string' || raw === '') return null;
    const box = JSON.parse(raw);
    if (!box || typeof box !== 'object' || !box.data) return null;
    if (Date.now() - Number(box.at || 0) > DETAIL_TTL_MS) return null;
    return box.data;
  } catch (error) {
    return null;
  }
}

function cacheSet(key, data) {
  try {
    host.storage.set(CACHE_PREFIX + key, JSON.stringify({ at: Date.now(), data: data }));
    cacheRemember(key);
  } catch (error) {
    // 缓存失败时退化为每次实时请求
  }
}

// ---------- 封面 ----------

function hostOf(url) {
  const match = /^https?:\/\/([^/?#]+)/i.exec(String(url || ''));
  return match ? match[1].toLowerCase() : '';
}

function isBrandImageHost(host) {
  if (host === '') return false;
  for (let i = 0; i < BRAND_IMAGE_DOMAINS.length; i++) {
    const domain = BRAND_IMAGE_DOMAINS[i];
    if (host === domain || host.endsWith('.' + domain)) return true;
  }
  return false;
}

/**
 * 封面规范化：
 * - 空值返回 ''（按规范不写占位图）；
 * - 协议相对地址补 https，http 升级为 https（App 默认 ATS 只走 https）；
 * - 18+ 品牌图床补 Referer（防盗链），其余图床原样返回。
 */
function coverOf(row) {
  let url = cleanText(row && (row.vod_pic || row.vod_pic_slide || row.vod_pic_thumb));
  if (url === '') return null;
  if (url.indexOf('//') === 0) url = 'https:' + url;
  url = url.replace(/^http:\/\//i, 'https://');
  if (!/^https:\/\//i.test(url)) return null;
  const host = hostOf(url);
  if (host === '') return null;
  if (!isBrandImageHost(host)) return { cover: url };
  return { cover: url, headers: { Referer: 'https://' + host + '/' } };
}

// ---------- 列表条目 ----------

function splitTags(value) {
  const out = [];
  const parts = cleanText(value).split(/[,，、/]/);
  for (let i = 0; i < parts.length; i++) {
    const tag = parts[i].trim();
    if (tag !== '' && out.indexOf(tag) < 0 && out.length < 12) out.push(tag);
  }
  return out;
}

function itemOf(row) {
  if (!row || typeof row !== 'object') return null;
  const id = cleanText(row.vod_id);
  const title = cleanText(row.vod_name);
  if (!/^\d+$/.test(id) || title === '') return null;
  const item = { id: id, title: title, remarks: cleanText(row.vod_remarks) };
  const cover = coverOf(row);
  if (cover !== null) {
    item.cover = cover.cover;
    if (cover.headers) item.coverHeaders = cover.headers;
  }
  const tags = splitTags(row.vod_class);
  if (tags.length > 0) item.tags = tags;
  const total = parseInt(cleanText(row.vod_total), 10);
  if (isFinite(total) && total > 0) item.episodeCount = total;
  return item;
}

async function listPage(pageNumber, typeId, keyword) {
  const params = [['page', pageNumber]];
  if (keyword !== '') params.push(['wd', keyword]);
  if (typeId !== '') params.push(['type_id', typeId]);
  const rows = await apiGet('list', params);
  if (!Array.isArray(rows)) throw host.error('E_PARSE', '牛牛视频列表数据格式无效');
  const items = [];
  for (let i = 0; i < rows.length; i++) {
    const item = itemOf(rows[i]);
    if (item !== null) items.push(item);
  }
  return { items: items, page: pageNumber, hasMore: rows.length >= PAGE_SIZE };
}

function categoryById(raw) {
  const id = cleanText(raw);
  for (let i = 0; i < CATEGORIES.length; i++) {
    if (CATEGORIES[i].id === id) return CATEGORIES[i];
  }
  return null;
}

function pageOf(value) {
  const number = parseInt(cleanText(value), 10);
  return isFinite(number) && number >= 1 ? number : 1;
}

// ---------- 详情与线路 ----------

async function detailData(vodId) {
  const cached = cacheGet(vodId);
  if (cached !== null) return cached;
  const data = await apiGet('detail', [['vod_id', vodId]]);
  if (!data || typeof data !== 'object') throw host.error('E_PARSE', '牛牛视频详情数据格式无效');
  cacheSet(vodId, data);
  return data;
}

function isDirect(url) {
  return /^https?:\/\//i.test(String(url || '').trim());
}

function lineOf(source, index) {
  const episodes = [];
  const raw = source && Array.isArray(source.episodes) ? source.episodes : [];
  for (let i = 0; i < raw.length; i++) {
    const episode = raw[i];
    if (episode && typeof episode.url === 'string' && episode.url.trim() !== '') {
      episodes.push({ url: episode.url.trim(), name: cleanText(episode.name) });
    }
  }
  if (episodes.length === 0) return null;
  const playerId = cleanText(source.player_id);
  return {
    playerId: playerId,
    key: playerId === '' ? 'line' + index : playerId,
    name: LINE_NAMES[playerId] || (playerId === '' ? '线路' + (index + 1) : playerId),
    direct: isDirect(episodes[0].url),
    episodes: episodes,
  };
}

/** 直链线路优先（token 线路在 idj1 里无法解析），没有任何直链时才退回 token 线路用于浏览。 */
function linesOf(data) {
  const all = [];
  const sources = Array.isArray(data && data.sources) ? data.sources : [];
  for (let i = 0; i < sources.length; i++) {
    const line = lineOf(sources[i], i);
    if (line !== null) all.push(line);
  }
  const direct = all.filter((line) => line.direct);
  const chosen = direct.length > 0 ? direct : all;
  const seenName = {};
  for (let i = 0; i < chosen.length; i++) {
    let name = chosen[i].name;
    if (seenName[name]) name = name + ' ' + (i + 1);
    seenName[name] = 1;
    chosen[i].shown = chosen[i].direct ? name : name + '（需解析）';
  }
  return chosen;
}

function introOf(data) {
  const info = cleanText(data.vod_blurb || data.vod_content);
  const meta = [cleanText(data.vod_year), cleanText(data.vod_area), cleanText(data.vod_class)]
    .filter((part) => part !== '')
    .join(' · ');
  if (meta === '') return info.slice(0, 1500);
  return (meta + '\n' + info).slice(0, 1500);
}

function episodeOf(line, vodId, index) {
  const episode = line.episodes[index];
  const label = episode.name === '' ? '第' + (index + 1) + '集' : episode.name;
  return { id: vodId + ':' + line.key + ':' + (index + 1), name: label };
}

// ---------- 播放 ----------

function parseEpisodeId(value) {
  const text = cleanText(value);
  const parts = text.split(':');
  if (parts.length !== 3) return null;
  if (!/^\d+$/.test(parts[0])) return null;
  const index = parseInt(parts[2], 10);
  if (!isFinite(index) || index < 1) return null;
  return { vodId: parts[0], key: parts[1], index: index };
}

function findLine(lines, key, name) {
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].key === key) return lines[i];
  }
  const wanted = cleanText(name).replace(/（需解析）$/, '');
  if (wanted !== '') {
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].name === wanted) return lines[i];
    }
  }
  if (/^line\d+$/.test(key)) {
    const index = parseInt(key.slice(4), 10) - 1;
    if (index >= 0 && index < lines.length) return lines[index];
  }
  return null;
}

function formatOf(url) {
  return /\.mp4(?:[?#]|$)/i.test(url) ? 'mp4' : 'hls';
}

export default {
  async home() {
    const categories = CATEGORIES.map((entry) => ({
      id: entry.id,
      name: entry.name,
      group: entry.group,
    }));
    let items = [];
    try {
      const first = await listPage(1, '1', '');
      items = first.items;
    } catch (error) {
      items = [];
    }
    return { categories: categories, items: items };
  },

  async category(arg) {
    const pageNumber = pageOf(arg && arg.page);
    const entry = categoryById(arg && arg.id);
    if (entry === null) throw host.error('E_PARSE', '牛牛视频没有这个分类');
    return listPage(pageNumber, entry.type, '');
  },

  async search(arg) {
    const pageNumber = pageOf(arg && arg.page);
    const keyword = cleanText(arg && arg.keyword);
    if (keyword === '') return { items: [], page: pageNumber, hasMore: false };
    return listPage(pageNumber, '', keyword);
  },

  async detail(arg) {
    const vodId = cleanText(arg && arg.id);
    if (!/^\d+$/.test(vodId)) throw host.error('E_PARSE', '牛牛视频影片 ID 无效');
    const data = await detailData(vodId);
    const title = cleanText(data.vod_name);
    if (title === '') throw host.error('E_NOT_FOUND', '牛牛视频影片资料不完整');
    const lines = linesOf(data);
    if (lines.length === 0) throw host.error('E_NOT_FOUND', '牛牛视频该影片暂无可播放线路');
    const out = {
      title: title,
      desc: introOf(data),
      lines: lines.map((line) => ({
        name: line.shown,
        episodes: line.episodes.map((episode, index) => episodeOf(line, vodId, index)),
      })),
    };
    const cover = coverOf(data);
    if (cover !== null) {
      out.cover = cover.cover;
      if (cover.headers) out.coverHeaders = cover.headers;
    }
    const tags = splitTags(data.vod_class);
    if (tags.length > 0) out.tags = tags;
    return out;
  },

  async play(arg) {
    const parsed = parseEpisodeId(arg && arg.episodeId);
    const fallbackId = cleanText(arg && arg.id);
    const vodId = parsed !== null ? parsed.vodId : fallbackId;
    if (!/^\d+$/.test(vodId)) throw host.error('E_PARSE', '牛牛视频播放信息无效，请刷新详情');
    const data = await detailData(vodId);
    const lines = linesOf(data);
    if (lines.length === 0) throw host.error('E_NOT_FOUND', '牛牛视频该影片暂无可播放线路');
    let line = null;
    let index = 1;
    if (parsed !== null) {
      line = findLine(lines, parsed.key, arg && arg.line);
      index = parsed.index;
    } else {
      line = findLine(lines, '', arg && arg.line) || lines[0];
    }
    if (line === null) throw host.error('E_NOT_FOUND', '牛牛视频该播放线路已失效，请刷新详情');
    const episode = line.episodes[index - 1];
    if (!episode) throw host.error('E_NOT_FOUND', '牛牛视频该集已失效，请刷新详情');
    if (!line.direct || !isDirect(episode.url)) {
      throw host.error(
        'E_NOT_FOUND',
        '「' + line.name + '」使用第三方解析线路，解析服务只提供 IP:端口 接口，App 安全策略不允许脚本访问，暂时无法播放。请切换其他资源线路。'
      );
    }
    return {
      streams: [
        {
          name: line.name,
          url: episode.url,
          format: formatOf(episode.url),
        },
      ],
    };
  },
};
