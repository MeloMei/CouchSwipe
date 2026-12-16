// Comment threads shaped like the Mac window reads them: text with sticker segments, photos, tags, nested replies.
import { mediaUrl } from './media.mjs';

const emoji = (name) => ({ emoji: name });
const photo = (name, width, height) => ({ name, width, height });

function entry(id, author, parts, extra = {}) {
  return {
    id, author, parts,
    meta: extra.meta ?? '2小时前 · 浙江',
    likes: extra.likes ?? '128',
    tags: extra.tags ?? [],
    photos: extra.photos ?? [],
    replies: extra.replies ?? [],
  };
}

const FILM_THREAD = [
  entry('c_film_01', '晚风吹过海棠', ['看到最后那场海边的戏，一句台词都没有，我却哭得不行', emoji('笑哭')], {
    meta: '昨天 · 浙江', likes: '2.4万', tags: ['置顶', '热评'],
    replies: [
      entry('r_film_01a', '阿橘不吃香菜', ['就是这种不说话的镜头最打人，上次这么难受还是看《海上钢琴师》'], { meta: '昨天 · 广东', likes: '1032' }),
      entry('r_film_01b', '老陈在路上', ['导演把所有情绪都压在了呼吸上，剪辑也克制，一点多余的音乐都没有'], { meta: '昨天 · 江苏', likes: '576', tags: ['作者'] }),
      entry('r_film_01c', '柚子味的猫', ['回复 阿橘不吃香菜：钢琴师那段我也记得，真的是一辈子的片子'], { meta: '18小时前 · 上海', likes: '203' }),
    ],
  }),
  entry('c_film_02', '山鬼', ['up 主这个解说节奏刚刚好，没有把结局剧透完，留了一点给我们自己去看'], {
    meta: '5小时前 · 四川', likes: '8613', tags: ['作者赞过'],
  }),
  entry('c_film_03', '一碗阳春面', ['这部我二刷了，第一遍看故事，第二遍看光', emoji('赞')], {
    meta: '3小时前 · 北京', likes: '5207',
    photos: [photo('pic-film-a', 900, 1200)],
  }),
  entry('c_film_04', '夏天的雨', [
    '有没有人和我一样，看到主角把信放进抽屉的时候，突然想起了自己没寄出去的那一封。',
    '那封信里写的话我到现在都记得，可是收信的人已经换了地址，也换了名字。',
    '很多事不是不想说，是错过了那个能说出口的时间。',
  ], { meta: '1天前 · 湖南', likes: '1.1万', tags: ['热评'] }),
  entry('c_film_05', '小满', ['配乐是谁的？结尾那段大提琴听得我鸡皮疙瘩都起来了'], {
    meta: '6小时前 · 福建', likes: '964',
    replies: [
      entry('r_film_05a', '不二', ['原声里有，第三首，我昨晚听了一整夜'], { meta: '4小时前 · 福建', likes: '88' }),
      entry('r_film_05b', '慢慢来比较快', ['加我一个，求歌单', emoji('爱心')], { meta: '3小时前 · 山东', likes: '12' }),
    ],
  }),
  entry('c_film_06', '海盐汽水', ['看完这一集我决定今晚早点睡，明天去给爸妈打个电话'], { meta: '7小时前 · 河南', likes: '3406' }),
  entry('c_film_07', '栗子熟了', ['房间的光线真的好会拍，好像整部片子都泡在傍晚里', emoji('微笑')], {
    meta: '2天前 · 广西', likes: '742',
    photos: [photo('pic-film-b', 900, 1200), photo('pic-film-c', 900, 1200)],
  }),
  entry('c_film_08', '白噪音', ['这个系列从第一集追到现在，每天睡前一集，比刷别的强多了'], { meta: '9小时前 · 重庆', likes: '2018', tags: ['作者赞过'] }),
  entry('c_film_09', '木头人', ['结局我有不同的看法，我觉得他根本没有离开，只是换了一种方式留下来'], {
    meta: '12小时前 · 天津', likes: '455',
    replies: [
      entry('r_film_09a', '云在青山', ['你这个角度我之前没想过，再去看一遍'], { meta: '10小时前 · 辽宁', likes: '31' }),
    ],
  }),
  entry('c_film_10', '桃子汽水', ['谁懂啊，片尾字幕走完我才敢擦眼泪', emoji('捂脸')], { meta: '1天前 · 湖北', likes: '6122' }),
  entry('c_film_11', '风里有糖', ['求更新下一部！上周说的那部公路片什么时候出'], { meta: '1天前 · 陕西', likes: '317', tags: ['作者回复过'] }),
  entry('c_film_12', '半夏', ['演员的眼神戏太好了，几乎没有一个多余的表情'], { meta: '3天前 · 云南', likes: '1503' }),
  entry('c_film_13', '落叶归根', ['我爸看这部的时候一句话没说，看完在阳台站了很久'], { meta: '2天前 · 吉林', likes: '9.8万', tags: ['热评'] }),
  entry('c_film_14', '小鹿乱撞', ['第一次发现解说也能这么好听，声音太适合睡前听了', emoji('赞')], { meta: '4天前 · 安徽', likes: '2290' }),
  entry('c_film_15', '雾里看花', ['片子很好，但是我想吐槽一下中文译名，和原名的意思差得有点远'], { meta: '5天前 · 江西', likes: '188' }),
  entry('c_film_16', '大鱼', ['看哭了，我已经三年没有回老家了，这个周末就买票', emoji('爱心')], { meta: '5天前 · 黑龙江', likes: '7340' }),
  entry('c_film_17', '怀旧的风', ['配图选得很用心，每一张都像是从电影里直接截出来的'], {
    meta: '6天前 · 山西', likes: '640',
    photos: [photo('pic-film-d', 900, 1200)],
  }),
  entry('c_film_18', '清溪', ['这种电影现在拍得越来越少了，慢，但是真'], { meta: '6天前 · 贵州', likes: '1246' }),
  entry('c_film_19', '阿宝', ['看到一半我妈走过来问我为什么哭，我说没事，眼睛进沙子了'], { meta: '1周前 · 河北', likes: '4415' }),
  entry('c_film_20', '蓝莓酸奶', ['已经收藏，周末带着家人一起看'], { meta: '1周前 · 内蒙古', likes: '97' }),
  entry('c_film_21', '无名', ['最后那首歌叫什么名字，找了半天没找到'], { meta: '1周前 · 新疆', likes: '56' }),
  entry('c_film_22', '朝花夕拾', ['这个合集真的值得追，没有一集是水的'], { meta: '2周前 · 海南', likes: '1809', tags: ['作者赞过'] }),
  entry('c_film_23', '一念', ['谢谢你把这些老片子重新讲给我们听', emoji('玫瑰')], { meta: '2周前 · 甘肃', likes: '2673' }),
  entry('c_film_24', '洛神', ['导演的长镜头用得太克制，每一次切换都恰到好处'], { meta: '3周前 · 宁夏', likes: '388' }),
];

const DAILY_THREAD = [
  entry('c_day_01', '早睡早起身体好', ['这个地方我上个月刚去过，人少风景好，推荐傍晚去', emoji('赞')], { meta: '3小时前 · 浙江', likes: '1.3万', tags: ['置顶'] }),
  entry('c_day_02', '小胖今天减肥了吗', ['拍得好舒服，节奏也舒服，一点都不赶'], {
    meta: '5小时前 · 广东', likes: '2310',
    replies: [
      entry('r_day_02a', '阿九', ['同感，看完整个人都松下来了'], { meta: '4小时前 · 广东', likes: '45' }),
      entry('r_day_02b', '柿子', ['剪辑的人是真的懂留白'], { meta: '3小时前 · 湖南', likes: '19' }),
    ],
  }),
  entry('c_day_03', '路过的云', ['背景音乐是什么，好好听'], { meta: '8小时前 · 四川', likes: '412' }),
  entry('c_day_04', '南风知我意', ['每天下班看一条你的视频，是我一天里最放松的时刻', emoji('爱心')], { meta: '1天前 · 上海', likes: '5628', tags: ['作者赞过'] }),
  entry('c_day_05', '麦田', ['第一次评论，因为这条真的拍到我心里去了'], { meta: '1天前 · 江苏', likes: '903', photos: [photo('pic-day-a', 900, 1200)] }),
  entry('c_day_06', '潮汐', ['请问用的什么相机？颜色太舒服了'], { meta: '2天前 · 北京', likes: '267', tags: ['作者回复过'] }),
  entry('c_day_07', '雨过天青', ['想去！周末就出发', emoji('微笑')], { meta: '2天前 · 福建', likes: '71' }),
  entry('c_day_08', '松子', ['这条评论区好温柔，大家都在好好说话'], { meta: '3天前 · 山东', likes: '1088' }),
  entry('c_day_09', '远山', ['看完想把手机放下，出门走一走'], { meta: '4天前 · 河南', likes: '3201' }),
  entry('c_day_10', '栀子', ['每一帧都能当壁纸'], { meta: '5天前 · 重庆', likes: '754' }),
  entry('c_day_11', '野蔷薇', ['视频里那家店在哪里？下次路过想去坐坐'], { meta: '1周前 · 广西', likes: '134' }),
  entry('c_day_12', '微光', ['谢谢分享，今天心情好了很多', emoji('玫瑰')], { meta: '1周前 · 陕西', likes: '88' }),
];

export const THREADS = { film: FILM_THREAD, daily: DAILY_THREAD };
export const PAGE_SIZE = 8;
export const REPLY_BATCH = 3;

export const totalLabel = (thread) => (thread === 'film' ? '2860' : '1.2万');

function plain(parts) {
  return parts.map((part) => (typeof part === 'string' ? part : `[${part.emoji}]`)).join('');
}

function segments(parts, base) {
  return parts.map((part) => (typeof part === 'string'
    ? { type: 'text', text: part }
    : { type: 'emoji', alt: `[${part.emoji}]`, url: mediaUrl(base, `emoji-${part.emoji}`) }));
}

/** Serializes one fixture entry the way `DouyinCommentItem.toDictionary()` does. */
export function commentDictionary(item, base, { replies = [], expandLabel = null } = {}) {
  return {
    id: item.id,
    author: item.author,
    avatarUrl: mediaUrl(base, `av-${item.author}`),
    segments: segments(item.parts, base),
    images: item.photos.map((p) => ({ url: mediaUrl(base, p.name), alt: '图片', width: p.width, height: p.height })),
    text: plain(item.parts),
    meta: item.meta,
    likes: item.likes,
    tags: item.tags,
    expandLabel,
    replies: replies.map((reply) => commentDictionary(reply, base)),
  };
}
