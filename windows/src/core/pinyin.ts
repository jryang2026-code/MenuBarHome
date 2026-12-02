const HAN_RE = /\p{Script=Han}/u;

// Ordered by CLDR `zh-u-co-pinyin` collation; each entry marks the block start of one toneless syllable.
const PINYIN_ANCHORS_RAW =
  "a:吖|ai:哎|an:安|ang:肮|ao:凹|ba:丷|bai:挀|ban:扳|bang:邦|bao:勹|bei:卑|ben:奔|beng:伻|bi:屄|bian:边|biao:标|bie:憋|bin:汃|bing:冫|bo:癶|bu:卜|" +
  "ca:擦|cai:偲|can:参|cang:仓|cao:撡|ce:冊|cen:嵾|ceng:噌|cha:叉|chai:芆|chan:辿|chang:伥|chao:抄|che:车|chen:抻|cheng:阷|chi:吃|chong:充|chou:抽|chu:出|chuai:揣|chuan:巛|chuang:刅|chui:吹|chun:旾|chuo:逴|ci:呲|cong:匆|cou:凑|cu:粗|cuan:汆|cui:崔|cun:邨|cuo:搓|" +
  "da:咑|dai:呆|dan:丹|dang:当|dao:刀|de:嘚|den:扥|deng:灯|di:氐|dian:敁|diao:刁|die:爹|ding:丁|diu:丟|dong:东|dou:吺|du:厾|duan:偳|dui:垖|dun:吨|duo:多|" +
  "e:妸|ei:诶|en:奀|er:儿|fa:发|fan:帆|fang:匚|fei:飞|fen:分|feng:丰|fo:仏|fou:紑|fu:夫|" +
  "ga:旮|gai:侅|gan:甘|gang:冈|gao:皋|ge:戈|gei:给|gen:根|geng:刯|gong:工|gou:勾|gu:估|gua:瓜|guai:乖|guan:关|guang:光|gui:归|gun:丨|guo:呙|" +
  "ha:哈|hai:咍|han:佄|hang:夯|hao:茠|he:诃|hei:黒|hen:拫|heng:亨|hong:叿|hou:齁|hu:乎|hua:花|huai:怀|huan:欢|huang:巟|hui:灰|hun:昏|huo:吙|" +
  "ji:讥|jia:加|jian:戋|jiang:江|jiao:艽|jie:阶|jin:巾|jing:坕|jiong:冂|jiu:丩|ju:凥|juan:姢|jue:噘|jun:军|" +
  "ka:咔|kai:开|kan:刊|kang:忼|kao:尻|ke:匼|kei:尅|ken:肎|keng:劥|kong:空|kou:抠|ku:刳|kua:夸|kuai:蒯|kuan:宽|kuang:匡|kui:亏|kun:坤|kuo:扩|" +
  "la:垃|lai:来|lan:兰|lang:啷|lao:捞|le:仂|lei:雷|leng:唥|li:哩|lian:奁|liang:良|liao:撩|lie:毟|lin:拎|ling:伶|liu:溜|long:龙|lou:瞜|lu:噜|luan:娈|lue:掠|lun:抡|luo:啰|" +
  "ma:妈|mai:埋|man:嫚|mang:牤|mao:猫|me:嚒|mei:坆|men:椚|meng:掹|mi:咪|mian:宀|miao:喵|mie:吀|min:民|ming:名|miu:谬|mo:摸|mou:哞|mu:毪|" +
  "na:拏|nai:腉|nan:囡|nang:囔|nao:孬|ne:疒|nei:娞|nen:恁|ni:妮|nian:拈|niang:娘|niao:鸟|nie:捏|nin:囜|ning:宁|niu:妞|nong:农|nou:羺|nu:奴|nuan:奻|nue:疟|nuo:挪|" +
  "o:噢|ou:讴|pa:妑|pai:拍|pan:眅|pang:乓|pao:抛|pei:呸|pen:喷|peng:匉|pi:丕|pian:囨|piao:剽|pie:氕|pin:姘|ping:乒|po:钋|pou:剖|pu:仆|" +
  "qi:七|qia:掐|qian:千|qiang:呛|qiao:悄|qie:苆|qin:亲|qing:靑|qiong:卭|qiu:恷|qu:区|quan:奍|que:炔|qun:夋|" +
  "ran:呥|rang:穣|rao:娆|re:惹|ren:人|reng:扔|ri:日|rong:戎|rou:禸|ru:嶿|ruan:堧|rui:桵|run:闰|ruo:捼|" +
  "sa:仨|sai:毢|san:三|sang:桒|sao:掻|se:閪|sen:森|seng:僧|sha:杀|shai:筛|shan:山|shang:伤|shao:弰|she:奢|shen:申|sheng:升|shi:尸|shou:収|shu:书|shua:刷|shuai:衰|shuan:闩|shuang:双|shui:脽|shun:吮|shuo:说|si:厶|song:忪|sou:凁|su:苏|suan:狻|sui:夊|sun:孙|suo:唆|" +
  "ta:他|tai:囼|tan:坍|tang:汤|tao:夲|te:忑|teng:熥|ti:剔|tian:天|tiao:旫|tie:帖|ting:厅|tong:炵|tou:偷|tu:凸|tuan:湍|tui:推|tun:吞|tuo:乇|" +
  "wa:屲|wai:歪|wan:弯|wang:尢|wei:危|wen:昷|weng:翁|wo:挝|wu:乌|" +
  "xi:夕|xia:呷|xian:仙|xiang:乡|xiao:灱|xie:些|xin:忄|xing:星|xiong:凶|xiu:休|xu:吁|xuan:吅|xue:疶|xun:坃|" +
  "ya:丫|yan:恹|yang:央|yao:幺|ye:倻|yi:一|yin:囙|ying:应|yo:哟|yong:佣|you:优|yu:込|yuan:囦|yue:曰|yun:晕|" +
  "za:帀|zai:災|zan:兂|zang:匨|zao:傮|ze:则|zei:贼|zen:怎|zeng:増|zha:扎|zhai:夈|zhan:枬|zhang:张|zhao:佋|zhe:蜇|zhen:贞|zheng:凧|zhi:之|zhong:中|zhou:州|zhu:朱|zhua:抓|zhuai:跩|zhuan:专|zhuang:妆|zhui:隹|zhun:宒|zhuo:拙|zi:孜|zong:宗|zou:邹|zu:租|zuan:钻|zui:厜|zun:尊|zuo:嘬";

const PINYIN_EXCEPTIONS_RAW =
  "a:嗄|ao:嚣艹|bai:呗|bao:剥|bei:陂|bin:頻|bo:泊簿啵趵|cha:刹嚓|chang:长長|chen:伧|cheng:樘|chi:郗|chuo:啜|cou:楱|cu:酢|" +
  "di:地|dia:嗲|duo:沲|e:阏|er:佴|fan:蕃|fo:佛|gai:胲|gua:呱|guo:掴|hao:镐|hei:嗨|hu:鹄鹘|huan:還|hui:珲|huo:灬|" +
  "jia:袷|jiao:嚼|jie:藉|jing:箐|ju:桔|jue:噱鳜|jun:隽|kan:凵|ke:课溘骒缂氪锞蚵|le:嘞|lia:俩|liang:靓|lu:偻|luo:跞|" +
  "mian:黾|min:玟|miu:缪|mo:貉麼|mu:牟|neng:能|ng:嗯|nian:粘辗|nie:乜|pa:耙|pan:丬|pi:芘|piao:莩骠|pin:拚|pu:埔|" +
  "qi:丌荠|qian:荨|qiao:峤|qie:茄慊|qin:覃|qiu:湫|shai:酾|shan:栅|shao:杓|shen:葚糁|sheng:晟|shui:谁|si:伺俟|" +
  "ta:沓|tan:弹镡|tang:饧|tiao:调苕調|tou:钭|tun:囤|tuo:拓|wan:莞|wo:喔|wu:於|xi:郄歙|xian:铣|xiao:削|xu:圩|xun:窨|" +
  "yan:剡阽|yao:铫|yi:仡荑|ying:荥|you:蝤|yuan:芫|yue:哕鑰|zai:仔|zhai:翟|zhen:溱|zhou:啁|zhua:爪|zhuang:幢|zhuo:琢|zi:茈|zui:咀";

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
  for (const part of PINYIN_ANCHORS_RAW.split("|")) {
    const sep = part.indexOf(":");
    if (sep <= 0) continue;
    const py = part.slice(0, sep);
    const ch = part.slice(sep + 1);
    anchors.push({ py, ch });
    charMap.set(ch, py);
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
  try {
    const candidate = new Intl.Collator("zh-u-co-pinyin");
    if (candidate.compare("啊", "吧") < 0 && candidate.compare("吧", "擦") < 0 && candidate.compare("阿", "座") < 0) {
      collator = candidate;
    }
  } catch {
    collator = null;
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
