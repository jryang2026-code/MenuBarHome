const HAN_RE = /\p{Script=Han}/u;

// Ordered by CLDR `zh-u-co-pinyin` collation using GB2312 Level-1 anchors (plus 3 Level-2 fallbacks: 岑/诶/耨).
const PINYIN_ANCHORS_RAW =
  "a:阿|ai:哎|an:安|ang:肮|ao:凹|" +
  "ba:八|bai:白|ban:扳|bang:邦|bao:包|bei:卑|ben:奔|beng:崩|bi:逼|bian:边|biao:标|bie:憋|bin:宾|bing:冰|bo:拨|bu:卜|" +
  "ca:擦|cai:猜|can:参|cang:仓|cao:操|ce:册|cen:岑|ceng:层|cha:叉|chai:拆|chan:掺|chang:昌|chao:抄|che:车|chen:郴|cheng:称|chi:吃|chong:充|chou:抽|chu:出|chuai:揣|chuan:川|chuang:疮|chui:吹|chun:春|chuo:戳|ci:疵|cong:匆|cou:凑|cu:粗|cuan:蹿|cui:崔|cun:村|cuo:搓|" +
  "da:搭|dai:呆|dan:丹|dang:当|dao:刀|de:得|deng:灯|di:低|dian:掂|diao:刁|die:爹|ding:丁|diu:丢|dong:东|dou:都|du:督|duan:端|dui:堆|dun:吨|duo:多|" +
  "e:讹|ei:诶|en:恩|er:儿|" +
  "fa:发|fan:帆|fang:方|fei:飞|fen:分|feng:丰|fou:否|fu:夫|" +
  "ga:嘎|gai:该|gan:甘|gang:冈|gao:皋|ge:戈|gei:给|gen:根|geng:庚|gong:工|gou:勾|gu:估|gua:瓜|guai:乖|guan:关|guang:光|gui:归|gun:辊|guo:郭|" +
  "ha:哈|hai:咳|han:酣|hang:夯|hao:毫|he:呵|hei:黑|hen:痕|heng:亨|hong:轰|hou:侯|hu:乎|hua:花|huai:怀|huan:欢|huang:荒|hui:灰|hun:昏|huo:豁|" +
  "ji:讥|jia:加|jian:奸|jiang:江|jiao:交|jie:阶|jin:巾|jing:京|jiong:炯|jiu:纠|ju:居|juan:娟|jue:撅|jun:军|" +
  "ka:咖|kai:开|kan:刊|kang:康|kao:考|ke:苛|ken:肯|keng:吭|kong:空|kou:抠|ku:枯|kua:夸|kuai:块|kuan:宽|kuang:匡|kui:亏|kun:坤|kuo:扩|" +
  "la:垃|lai:来|lan:兰|lang:郎|lao:捞|le:乐|lei:雷|leng:棱|li:哩|lia:俩|lian:连|liang:良|liao:撩|lie:列|lin:拎|ling:伶|liu:溜|long:龙|lou:娄|lu:卢|luan:孪|lue:掠|lun:抡|luo:罗|" +
  "ma:妈|mai:埋|man:蛮|mang:忙|mao:猫|me:么|mei:没|men:门|meng:萌|mi:眯|mian:眠|miao:苗|mie:灭|min:民|ming:名|miu:谬|mo:摸|mou:谋|mu:母|" +
  "na:拿|nai:乃|nan:男|nang:囊|nao:挠|ne:呢|nei:馁|nen:嫩|neng:能|ni:妮|nian:拈|niang:娘|niao:鸟|nie:捏|nin:您|ning:宁|niu:牛|nong:农|nou:耨|nu:奴|nuan:暖|nue:疟|nuo:挪|" +
  "o:哦|ou:欧|" +
  "pa:趴|pai:拍|pan:潘|pang:乓|pao:抛|pei:呸|pen:喷|peng:抨|pi:批|pian:偏|piao:飘|pie:撇|pin:拼|ping:乒|po:坡|pou:剖|pu:仆|" +
  "qi:七|qia:掐|qian:千|qiang:呛|qiao:悄|qie:且|qin:亲|qing:青|qiong:穷|qiu:丘|qu:区|quan:圈|que:炔|qun:裙|" +
  "ran:然|rang:瓤|rao:饶|re:惹|ren:人|reng:扔|ri:日|rong:戎|rou:柔|ru:如|ruan:阮|rui:蕊|run:闰|ruo:若|" +
  "sa:撒|sai:塞|san:三|sang:桑|sao:搔|se:色|sen:森|seng:僧|sha:杀|shai:筛|shan:山|shang:伤|shao:捎|she:奢|shen:申|sheng:升|shi:尸|shou:收|shu:书|shua:刷|shuai:衰|shuan:拴|shuang:双|shui:水|shun:吮|shuo:说|si:丝|song:松|sou:搜|su:苏|suan:酸|sui:虽|sun:孙|suo:唆|" +
  "ta:他|tai:胎|tan:坍|tang:汤|tao:涛|te:特|teng:疼|ti:剔|tian:天|tiao:挑|tie:帖|ting:厅|tong:通|tou:偷|tu:凸|tuan:湍|tui:推|tun:吞|tuo:托|" +
  "wa:哇|wai:歪|wan:弯|wang:汪|wei:危|wen:温|weng:翁|wo:挝|wu:乌|" +
  "xi:夕|xia:虾|xian:仙|xiang:乡|xiao:宵|xie:些|xin:心|xing:星|xiong:凶|xiu:休|xu:吁|xuan:轩|xue:靴|xun:勋|" +
  "ya:丫|yan:烟|yang:央|yao:妖|ye:掖|yi:一|yin:因|ying:应|yo:哟|yong:佣|you:优|yu:迂|yuan:冤|yue:曰|yun:晕|" +
  "za:匝|zai:灾|zan:咱|zang:赃|zao:遭|ze:则|zei:贼|zen:怎|zeng:增|zha:扎|zhai:斋|zhan:沾|zhang:张|zhao:招|zhe:遮|zhen:贞|zheng:争|zhi:之|zhong:中|zhou:州|zhu:朱|zhua:抓|zhuai:拽|zhuan:专|zhuang:妆|zhui:追|zhun:谆|zhuo:拙|zi:孜|zong:宗|zou:邹|zu:租|zuan:钻|zui:嘴|zun:尊|zuo:昨";

const PINYIN_EXCEPTIONS_RAW =
  "a:嗄|ao:嚣艹|bai:呗掰|bao:剥勹|bei:陂|bin:玢頻|bing:冫|bo:泊簿啵趵|ceng:噌|cha:刹嚓|chan:觇|chang:长伥長|chen:伧抻|cheng:柽樘|" +
  "chi:郗|chuan:巛|chuo:啜踔|ci:呲|cou:楱|cu:酢|cuan:汆撺镩|da:耷哒嗒|di:地氐|dia:嗲|du:嘟|duo:沲|e:阏屙婀|er:佴|" +
  "fan:蕃|fang:匚|fo:佛|fou:缶|ga:旮|gai:胲|gua:呱|gun:丨衮绲|guo:埚掴呙|han:顸蚶|hao:镐蒿薅嚆蚝|he:诃|hei:嗨|hu:鹄鹘|" +
  "huan:還|huang:肓|hui:珲|huo:劐灬锪耠|jia:袷|jian:戋|jiao:嚼艽|jie:藉|jing:箐|jiong:冂迥炅扃|ju:桔|jue:噘噱鳜|jun:隽|ka:咔|" +
  "kan:凵|kao:尻|ke:蚵|ku:刳|kuai:蒯|lang:啷|le:仂嘞|leng:塄|lian:奁|liang:靓|lie:咧|lu:偻撸噜|luan:娈|luo:跞|" +
  "man:颟|mang:邙|meng:虻|mi:咪|mian:宀黾|miao:喵|mie:咩|min:玟|miu:缪|mo:貉麼|mou:侔哞眸|mu:牟毪|nan:囡|nang:囔|" +
  "nao:孬呶|ne:讷疒|nen:恁|ng:嗯|nian:粘辗|nie:乜|niu:妞|o:噢|ou:讴|pa:耙|pan:丬|peng:怦|pi:丕芘|piao:剽莩骠缥|" +
  "pie:氕|pin:拚姘|po:钋|pu:埔|qi:丌荠|qian:荨|qiao:峤|qie:茄慊|qin:覃|qiong:邛|qiu:湫|quan:悛|qun:逡|ran:蚺|" +
  "rang:禳|rao:荛娆|rui:蕤|sa:仨挲|shai:酾|shan:栅|shao:杓|shen:葚糁|sheng:晟|shuan:闩|shui:谁氵|si:伺俟厶纟|song:忪|sou:嗖|" +
  "suan:狻|ta:沓|tan:弹镡|tang:饧|te:忒忑|tiao:调佻苕調|tou:钭|tun:囤|tuo:拓乇|wan:莞|wang:尢|wo:喔|wu:於|xi:郄歙|" +
  "xia:呷|xian:铣|xiao:削哓骁枭枵|xin:忄|xu:圩|xun:窨|yan:剡阽恹|yao:夭吆幺铫|yi:仡荑|ying:荥|you:蝤|yu:纡|yuan:芫鸢|yue:哕鑰|" +
  "zai:仔|zan:簪糌|zhai:翟|zhao:钊|zhe:蜇|zhen:溱|zhou:啁|zhua:爪|zhuang:幢|zhui:隹|zhun:肫窀|zhuo:琢|zi:茈|zui:咀|" +
  "zuo:嘬";

const POLYPHONE_PHRASES_RAW =
  "重庆:chong qing|重慶:chong qing|重复:chong fu|重新:chong xin|重启:chong qi|重啟:chong qi|" +
  "音乐:yin yue|音樂:yin yue|乐器:yue qi|樂器:yue qi|乐队:yue dui|樂隊:yue dui|" +
  "长虹:chang hong|長虹:chang hong|长度:chang du|长条:chang tiao|长灯:chang deng|长按:chang an|长亮:chang liang|长通电:chang tong dian|" +
  "成长:cheng zhang|长大:zhang da|增长:zeng zhang|家长:jia zhang|" +
  "空调:kong tiao|空調:kong tiao|调光:tiao guang|調光:tiao guang|调节:tiao jie|調節:tiao jie|调色:tiao se|調色:tiao se|" +
  "调暗:tiao an|調暗:tiao an|调亮:tiao liang|調亮:tiao liang|调高:tiao gao|調高:tiao gao|调低:tiao di|調低:tiao di|" +
  "调到:tiao dao|調到:tiao dao|调成:tiao cheng|调至:tiao zhi|调为:tiao wei|微调:wei tiao|声调:sheng diao|单调:dan diao|音调:yin diao|" +
  "睡觉:shui jiao|睡覺:shui jiao|午觉:wu jiao|觉得:jue de|覺得:jue de|" +
  "阅读角:yue du jiao|閱讀角:yue du jiao|角落:jiao luo|转角:zhuan jiao|墙角:qiang jiao|死角:si jiao|角度:jiao du|角色:jue se|主角:zhu jue|" +
  "运行:yun xing|運行:yun xing|行走:xing zou|执行:zhi xing|執行:zhi xing|银行:yin hang|一行:yi hang|" +
  "屏幕:ping mu|屏风:ping feng|息屏:xi ping|锁屏:suo ping|亮屏:liang ping|中控屏:zhong kong ping|家庭屏:jia ting ping|" +
  "朝阳:chao yang|朝南:chao nan|朝北:chao bei|朝东:chao dong|朝西:chao xi|" +
  "房间:fang jian|房間:fang jian|卫生间:wei sheng jian|衛生間:wei sheng jian|洗手间:xi shou jian|洗手間:xi shou jian|" +
  "衣帽间:yi mao jian|衣帽間:yi mao jian|储物间:chu wu jian|儲物間:chu wu jian|茶水间:cha shui jian|工作间:gong zuo jian|中间:zhong jian|时间:shi jian|间隔:jian ge|" +
  "露台:lu tai|露臺:lu tai|露水:lu shui|露面:lou mian|暖和:nuan huo|和室:he shi|温和:wen he|" +
  "传感器:chuan gan qi|傳感器:chuan gan qi|传感:chuan gan|傳感:chuan gan|传真:chuan zhen|" +
  "干衣:gan yi|乾衣:gan yi|烘干:hong gan|烘乾:hong gan|干净:gan jing|干燥:gan zao|干湿:gan shi|干活:gan huo|" +
  "扫地:sao di|掃地:sao di|地暖:di nuan|落地:luo di|地板:di ban|地漏:di lou|扫把:sao ba|把手:ba shou|" +
  "方便:fang bian|便宜:pian yi|收藏:shou cang|藏蓝:zang lan|着火:zhao huo|睡着:shui zhao|着色:zhuo se|" +
  "薄雾:bo wu|薄荷:bo he|系统:xi tong|系統:xi tong|系数:xi shu|系带:ji dai|省电:sheng dian|省電:sheng dian|反省:fan xing|" +
  "弹琴:tan qin|弹窗:tan chuang|数据:shu ju|数显:shu xian|数字:shu zi|卡槽:ka cao|卡顿:ka dun|关卡:guan qia|" +
  "出差:chu chai|差价:cha jia|降噪:jiang zao|降温:jiang wen|投降:tou xiang|" +
  "模式:mo shi|模组:mo zu|模型:mo xing|模板:mo ban|模具:mu ju|强风:qiang feng|强弱:qiang ruo|勉强:mian qiang|" +
  "旋转:xuan zhuan|转速:zhuan su|转向:zhuan xiang|看护:kan hu|看门:kan men|看电视:kan dian shi|监控:jian kong|" +
  "了解:liao jie|明了:ming liao|落叶:luo ye|单人:dan ren|单控:dan kong|单开:dan kai|单火:dan huo|" +
  "重量:zhong liang|重要:zhong yao|重心:zhong xin|沉重:chen zhong|绿米:lu mi|綠米:lu mi|绿灯:lu deng|綠燈:lu deng|车库门:che ku men|車庫門:che ku men";

interface PinyinAnchor {
  readonly py: string;
  readonly ch: string;
}

export interface PinyinOptions {
  readonly toneType?: "none";
  readonly pattern?: "pinyin" | "first";
  readonly type?: "string" | "array";
}

let initialized = false;
let collator: Intl.Collator | null = null;
const anchors: PinyinAnchor[] = [];
const charMap = new Map<string, string>();
const phraseMap = new Map<string, readonly string[]>();
let maxPhraseLen = 1;

function ensureInitialized(): void {
  if (initialized) return;
  initialized = true;
  try {
    const candidate = new Intl.Collator("zh-u-co-pinyin");
    if (candidate.compare("啊", "吧") < 0 && candidate.compare("吧", "擦") < 0 && candidate.compare("阿", "座") < 0) {
      collator = candidate;
    }
  } catch {
    collator = null;
  }
  const parsed: PinyinAnchor[] = [];
  for (const part of PINYIN_ANCHORS_RAW.split("|")) {
    const sep = part.indexOf(":");
    if (sep <= 0) continue;
    const py = part.slice(0, sep);
    const ch = part.slice(sep + 1);
    parsed.push({ py, ch });
    charMap.set(ch, py);
  }
  if (collator) {
    for (let i = 0; i < parsed.length; i += 1) {
      const cur = parsed[i]!;
      const prev = anchors[anchors.length - 1];
      const next = parsed[i + 1];
      if (prev && collator.compare(prev.ch, cur.ch) >= 0) continue;
      if (next && collator.compare(cur.ch, next.ch) >= 0) continue;
      anchors.push(cur);
    }
  } else {
    anchors.push(...parsed);
  }
  for (const part of PINYIN_EXCEPTIONS_RAW.split("|")) {
    const sep = part.indexOf(":");
    if (sep <= 0) continue;
    const py = part.slice(0, sep);
    for (const ch of part.slice(sep + 1)) charMap.set(ch, py);
  }
  for (const part of POLYPHONE_PHRASES_RAW.split("|")) {
    const sep = part.indexOf(":");
    if (sep <= 0) continue;
    const phrase = part.slice(0, sep);
    phraseMap.set(phrase, part.slice(sep + 1).split(" "));
    if (phrase.length > maxPhraseLen) maxPhraseLen = phrase.length;
  }
}

function lookupHanChar(ch: string): string {
  const cached = charMap.get(ch);
  if (cached !== undefined) return cached;
  if (!collator || anchors.length === 0) return ch;
  let lo = 0;
  let hi = anchors.length - 1;
  let ans = 0;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (collator.compare(anchors[mid]!.ch, ch) <= 0) {
      ans = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  const py = anchors[ans]?.py ?? ch;
  charMap.set(ch, py);
  return py;
}

function tokenizePinyin(raw: string, pattern: "pinyin" | "first"): string[] {
  ensureInitialized();
  const chars = Array.from(raw);
  const out: string[] = [];
  let i = 0;
  while (i < chars.length) {
    const ch = chars[i]!;
    if (!HAN_RE.test(ch)) {
      out.push(ch);
      i += 1;
      continue;
    }
    let matched: readonly string[] | undefined;
    let matchedLen = 0;
    const limit = Math.min(maxPhraseLen, chars.length - i);
    for (let len = limit; len >= 2; len -= 1) {
      const hit = phraseMap.get(chars.slice(i, i + len).join(""));
      if (hit) {
        matched = hit;
        matchedLen = len;
        break;
      }
    }
    if (matched) {
      for (const syl of matched) out.push(pattern === "first" ? (syl[0] ?? "") : syl);
      i += matchedLen;
      continue;
    }
    const syl = lookupHanChar(ch);
    out.push(pattern === "first" ? (syl[0] ?? "") : syl);
    i += 1;
  }
  return out;
}

export function pinyin(text: string, options: PinyinOptions & { readonly type: "array" }): string[];
export function pinyin(text: string, options?: PinyinOptions): string;
export function pinyin(text: string, options: PinyinOptions = {}): string | string[] {
  const tokens = tokenizePinyin(text, options.pattern ?? "pinyin");
  return options.type === "array" ? tokens : tokens.join(" ");
}
