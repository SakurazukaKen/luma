// This exact file also runs in an isolated JavaScriptCore context in the Mac editor.
// Return editable PhotoSearch rules. Never interpret a description as executable code.
globalThis.validateLumaTag = function (field, value) {
  if (field === "pitch" && !["俯拍", "平拍", "仰拍"].includes(value)) throw Error("机位请选择俯拍、平拍或仰拍");
  if (field !== "background" && field !== "pose") return;
  const pose = field === "pose";
  if (!value || [...value].length > (pose ? 40 : 77) || pose && /[,，、]/.test(value) ||
      /[\p{C}\p{Z}]/u.test(value.replace(/ /g, "")) || /(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\/.test(value)) {
    throw Error(pose ? "每项填写一个姿势标签，限 1–40 字，不能包含路径" : "背景名称限 1–77 个可见字符，请勿填写路径");
  }
};

const lumaSeparators = /[,，、;；。\n]+/;
const lumaAction = /^(持剑|扶帽|举左手|举右手|坐姿|站姿|蹲姿)的(.+)$/;
globalThis.lumaNeedsCharacters = source => source.length <= 1024 &&
  source.split(lumaSeparators).some(part => lumaAction.test(part.trim()));

globalThis.parseLumaQuery = function (source, characters = []) {
  const include = [], exclude = [], description = [];
  const fields = { 文件名: "filename", 路径: "path", 文件夹: "path", 关键词: "text",
    相机: "camera", 设备: "camera", 机身: "camera", 镜头: "lens",
    机位: "pitch", 背景: "background", 姿势: "pose", 动作: "pose",
    模特: "model", 作品: "work", 角色: "character", 服装: "costume", 同框: "together",
    发色: "hair", 头发颜色: "hair", 衣色: "clothing", 服装颜色: "clothing", 衣服颜色: "clothing",
    瞳色: "iris", 瞳孔颜色: "iris", 虹膜颜色: "iris" };

  function date(value, end) {
    const [year, month, day] = value.match(/\d+/g).map(Number);
    const m = month ?? (end ? 12 : 1);
    const d = day ?? (end ? new Date(Date.UTC(year, m, 0)).getUTCDate() : 1);
    const result = new Date(Date.UTC(year, m - 1, d));
    if (year < 1000 || m < 1 || m > 12 || result.getUTCDate() !== d) throw Error("请检查拍摄日期");
    return result.toISOString().slice(0, 10);
  }
  function stars(value) {
    return /^\d$/.test(value) ? Number(value) : "零一二三四五".indexOf(value.replace("两", "二"));
  }
  function range(field, a, b, side) {
    if (a > b || field === "stars" && b > 5 || field !== "stars" && a <= 0) throw Error("请检查条件范围");
    if (side && /以上|起|之后|以后/.test(side)) return { [field]: { _0: a } };
    if (side) return { [field]: { _1: b } };
    return { [field]: { _0: a, _1: b } };
  }

  const text = source.normalize("NFC").trim();
  if (text.length > 1024) throw Error("请精简搜索条件");
  // Shorthand is safe only for a whole phrase and a unique catalog name
  // or accepted alias. Keep ambiguous names and ordinary prose as descriptions.
  const parts = text.split(lumaSeparators).map(part => part.trim());
  const actions = new Map();
  const key = name => name.trim().normalize("NFKC").toLowerCase();
  for (const part of parts) {
    const match = part.match(lumaAction);
    if (!match) continue;
    const name = key(match[2]);
    if (characters.filter(names => names.some(alias => key(alias) === name)).length === 1) actions.set(part, match);
  }
  let any = false, all = false;
  // Backgrounds and poses use NFC and exact text. Keep names like Ａ座与花园 intact
  // unless the conjunction starts another explicit condition.
  const conjunction = /或者|或|并且|且|以及|与|排除|不要|不含/g;
  const nextField = new RegExp("(?:" + conjunction.source + ")(?=\\s*(?:" +
    Object.keys(fields).join("|") + "|未评分|星级|评分|日期|拍摄日期|焦距|焦段|等效|实际|[零一二两三四五]星|[0-9]))", "g");
  // Consume the whole conjunction, so 并且 doesn't split again at 且.
  const split = (part, separator) => part.replace(separator, "、$&").split("、");
  const grouped = parts.flatMap(part => {
    if (actions.has(part)) return part;
    if (/(?:^|或者|或|并且|且|以及|与)\s*(?:排除|不要|不含)?\s*[:：]?\s*(?:背景|姿势|动作)/.test(part)) {
      return split(part, nextField).map(piece => /背景|姿势|动作/.test(piece) ? piece : piece.normalize("NFKC"));
    }
    part = part.normalize("NFKC");
    const pair = part.match(/^\s*(排除|不要|不含)?\s*(?:模特)?(.+?)(?:与|和|\+)(?:模特)?(.+?)同框\s*$/);
    if (pair) return (pair[1] || "") + "同框 " + pair[2] + "+" + pair[3].replace(/[与和]/g, "+");
    return split(part, conjunction);
  });
  for (let piece of grouped) {
    const alternative = /^或/.test(piece);
    const before = include.length;
    piece = piece.replace(/^(?:或者|或|并且|且|以及|与)/, "").trim();
    if (!piece && alternative) throw Error("请补全任一条件");
    while (piece) {
      const negative = /^(排除|不要|不含)/.test(piece);
      piece = piece.replace(/^(排除|不要|不含)\s*[:： ]?\s*/, "");
      if (!piece) throw Error("请补全排除条件");
      const list = negative ? exclude : include;
      let match;
      if (!negative && (match = actions.get(piece))) {
        list.push({ pose: { _0: match[1] } }, { character: { _0: match[2].trim() } });
        all = true;
      } else if (actions.size && !negative && (match = piece.match(/^(逆光|顺光|侧光|侧逆光|顶光)(仰拍|平拍|俯拍)$/))) {
        description.push(match[1]);
        list.push({ pitch: { _0: match[2] } });
      } else if (!negative && (match = piece.match(/^模特\s*(.+?)\s*扮演\s*(?:角色)?(.+)$/))) {
        list.push({ model: { _0: match[1] } }, { character: { _0: match[2] } });
        all = true;
      } else if ((match = piece.match(/^(机位|背景|姿势|动作)\s*[:：]?\s*(.*)$/))) {
        const field = fields[match[1]];
        globalThis.validateLumaTag(field, match[2]);
        list.push({ [field]: { _0: match[2] } });
      } else if ((match = piece.match(/^(文件名|路径|文件夹|关键词|相机|设备|机身|镜头|模特|作品|角色|发色|头发颜色|衣色|服装颜色|衣服颜色|瞳色|瞳孔颜色|虹膜颜色|服装|同框)\s*[: ]?\s*(.+)$/))) {
        list.push({ [fields[match[1]]]: { _0: match[2] } });
      } else if ((match = piece.match(/^(?:拍摄日期|日期)?[: ]*(\d{4}(?:年(?:\d{1,2}月(?:\d{1,2}[日号])?)?|[-/]\d{1,2}[-/]\d{1,2}))(?:\s*(?:至|到|~|—)\s*(\d{4}(?:年(?:\d{1,2}月(?:\d{1,2}[日号])?)?|[-/]\d{1,2}[-/]\d{1,2})))?(之后|以后|之前|以前|起)?/))) {
        list.push(range("day", date(match[1]), date(match[2] ?? match[1], true), match[3]));
      } else if ((match = piece.match(/^未评分/))) {
        list.push(range("stars", 0, 0));
      } else if ((match = piece.match(/^(?:星级|评分)?[: ]*([零一二两三四五0-9])(?:星?\s*[-至到~—]\s*([零一二两三四五0-9]))?\s*星(以上|以下|起)?/))) {
        list.push(range("stars", stars(match[1]), stars(match[2] ?? match[1]), match[3]));
      } else if ((match = piece.match(/^(等效|实际)?(?:焦距|焦段)?[: ]*(\d+(?:\.\d+)?)(?:\s*(?:mm|毫米)?\s*[-至到~—]\s*(\d+(?:\.\d+)?))?\s*(?:mm|毫米)(以上|以下|起)?/i))) {
        list.push(range(match[1] === "等效" ? "equivalent" : "focalLength",
          Number(match[2]), Number(match[3] ?? match[2]), match[4]));
      } else {
        if (negative) throw Error("请注明排除的字段，如 排除路径 花絮");
        description.push(piece);
        break;
      }
      piece = piece.slice(match[0].length).trim();
    }
    if (include.length > before && before > 0) {
      if (alternative) any = true;
      else all = true;
    }
  }
  if (all && any) throw Error("请统一使用全部或任一包含条件，排除始终生效");
  if (include.length + exclude.length > 32) throw Error("最多 32 项条件");
  const query = include.length || exclude.length ? description.join("、") : source.trim();
  return { search: { include, exclude, any }, query };
};
