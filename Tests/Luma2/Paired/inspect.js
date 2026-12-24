// Only use page controls and pixels from this synthetic, file-backed viewer.
const get = id => document.getElementById(id);
const canvas = document.querySelector("canvas");
const set = (id, value) => {
    get(id).value = value;
    get(id).dispatchEvent(new Event("change", {bubbles: true}));
};
const key = key => canvas.dispatchEvent(new KeyboardEvent("keydown", {key}));
const aim = side => document.querySelector('[data-view="' + side + '"]').click();
switch (step) {
case "style":
    set("surface-face", "lady");
    set("surface-hair", "twin");
    get("whole-body").click();
    document.querySelector('[data-focal="85"]').click();
    aim("front");
    key("ArrowRight");
    break;
case "toggle": get("surface-gaze").click(); break;
case "pitch": key("ArrowUp"); break;
case "side": aim("left"); break;
case "back": aim("back"); break;
case "return": aim("front"); key("ArrowRight"); break;
}
await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
const {width,height} = canvas;
if (!width || !height || canvas.hidden || !get("error").hidden) throw Error("no canvas");
const pixels = canvas.getContext("2d").getImageData(0,0,width,height).data;
const hash = await crypto.subtle.digest("SHA-256",pixels);
const digest = Array.from(new Uint8Array(hash), n => n.toString(16).padStart(2,"0")).join("");
return [digest, get("surface-gaze").getAttribute("aria-pressed"), get("surface-face").value,
    get("surface-hair").value, get("whole-body").getAttribute("aria-pressed"), get("lens-reading").textContent];
