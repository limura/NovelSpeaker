/*
 * WebSpeechViewTool で WkWebView に注入する utility script
 */

function GetPageElementArray(SiteInfo){
  if("data" in SiteInfo && "pageElement" in SiteInfo.data){
    return document.evaluate(SiteInfo.data.pageElement, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
  }
  return undefined;
}

function GetNextLink(SiteInfo){
  if("data" in SiteInfo && "nextLink" in SiteInfo.data){
    return document.evaluate(SiteInfo.data.pageElement, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
  }
  return undefined;
}

function isVerticalMode(element) {
    return element && element.style && element.style.writing-mode && element.style.writing-mode.indexOf("vertical") >= 0;
}

// margin はWebViewの幅や高さに対する比率(0.3とか)を指定する
function ScrollToElement(element, index, margin) {
  let range = new Range();
  range.selectNode(element);
  // 何故か //body が対象になっている時があって、その時は謎の挙動(次のTextNodeの全ての分だけスクロールするようになる)をするので index を一つずらすことで Text を選択されるようにすることで謎の挙動を回避します。
  if(index == 0 && (range.endContainer instanceof HTMLBodyElement || range.startContainer instanceof HTMLBodyElement)){
    index = 1;
  }
  if(index > 0){
    range.setStart(element, index);
    try {
      range.setEnd(element, index+1);
    }catch(e){
        console.log(`ScrollToElement() range.setEnd(element, ${index+1}) got error: ${e}`);
    }
  }
  let xMargin = window.innerWidth * margin;
  let yMargin = window.innerHeight * margin;
  rect = range.getBoundingClientRect();
  if(rect.x == 0 && rect.y == 0) { return; }
  //const isVertical = isVerticalMode(element);
  let x = window.pageXOffset + rect.left - xMargin;
  let y = window.pageYOffset + rect.top - window.innerHeight + yMargin;
  window.scrollTo({left: x, top: y, behavior: "smooth"});
  //console.log(["ScrollToElement: " + x + ", " + y + " rect: " + rect.x + ", " + rect.y, "rect.left", rect.left, "pageXOffset", window.pageXOffset, "xMargin", xMargin, `${element.textContent}`]);
}

// margin はWebViewの幅や高さに対する比率(0.3とか)を指定する
function ScrollToIndex(index, margin, preferLeadingSection = false){
  // index がコンテンツの最大文字数以上になってると undefined を返すのが通常の動作なのだけれど、
  // 内部データ的に index が最大文字数と同じ値かそれ以上になる事があるぽい？ので
  // 怪しく 最大文字数 - 1 にまるめてしまいます(´・ω・`)
  let textLength = novelSpeakerSectionTextLength ?? GenerateWholeText(elementArray, 0).length;
  if(textLength && index >= textLength) {
    index = textLength - 1;
  }
  if (NovelSpeakerSectionSnap.enabled) {
    const rect = ReaderCharacterRect(index);
    if (rect) NovelSpeakerSectionSnap.reveal(rect, preferLeadingSection);
    return;
  }
  let elementData = SearchElementFromIndex(elementArray, index);
  if(elementData){
    ScrollToElement(elementData.element, elementData.index, margin);
  }
}

// 発話位置への自動スクロールが一時停止している間 true になる。
// この間はハイライト(canvas)だけ動かして、selection の張り替えはしない。
// 張り替えてしまうと、ユーザが長押しで作った選択範囲を毎ブロック奪ってしまい、
// 「ここから発話開始」が位置を取れなくなる(位置は window.getSelection() から読んでいるため)。
let novelSpeakerKeepUserSelection = false;
function SetKeepUserSelection(value){
  novelSpeakerKeepUserSelection = value ? true : false;
  return "OK";
}

// Highlight 用のspan
let highligtElement = document.createElement("canvas");
highligtElement.style.cssText = "user-select: none; background: rgba(0,255,0,0.3); z-index: 10000; position: absolute; border-radius: 3px;";
document.body.appendChild(highligtElement);

function HighlightSpeechSentence(element, text, index, length, preserveSelection = false){
  if (typeof NovelSpeakerPageSearch !== "undefined" && NovelSpeakerPageSearch.isActive()) return;
  //element.parentNode.scrollIntoView(true); // TEXT_NODE には scrollIntoView が無いっぽい(´・ω・`)
  let range = new Range();
  //range.selectNodeContents(element); // selectNodeContents() では子要素が無いと駄目
  range.selectNode(element);
  if(index > 0){
    range.setStart(element, index);
  }
  if(length <= 0){
    length = 1;
  }
  //console.log("range.setEnd()", element, index, index + length);
  if(text.length >= index + length) {
    range.setEnd(element, index + length);
  }else{
      console.log("text.length < index + length: " + text.length + " < " + index + " + " + length);
  }
  // selection で現在位置を表示するのが難しそうなので、現在位置を表示するための element を上に重ねる事にします。
  const rect = range.getBoundingClientRect();
  if(highligtElement){
    // getBoundingClientRect() だと、行の折返しを跨ぐ場合には「跨いでいる2行全体分」の範囲が返されるため、
    // なんとなく「1行分の高さの正方形」にする事にする。
    var w = rect.width;
    var h = rect.height;
    var left = rect.x + window.pageXOffset;
    var top = rect.y + window.pageYOffset;
    if(w > window.innerWidth / 2) {
      h = h / 2;
      w = h;
      top += h; // 横書きの場合はそのままだと上側(y軸的に少ない数字側)になってしまうので、h分 だけ下にずらす)
    }else if(h > window.innerHeight / 2){
      w = w / 2;
      h = w;
      //left += w; // 縦書きの場合はずらす先が左側(x軸的に少ない数字側)なので動かす必要はない
    }
    highligtElement.style.left = `${left}px`;
    highligtElement.style.top = `${top}px`;
    highligtElement.style.width = `${w}px`;
    highligtElement.style.height = `${h}px`;
    //console.log(`left: ${rect.x + window.pageXOffset}(${rect.x} + ${window.pageXOffset}) -> ${left}, top: ${rect.y + window.pageYOffset}(${rect.y} + ${window.pageYOffset}) -> ${top}, width: ${rect.width}, height: ${rect.height}, wh: ${w}/${h}, window: ${window.innerWidth}, ${window.innerHeight}, pageOffset: ${window.pageXOffset}, ${window.pageYOffset}`);
  }

  if(!novelSpeakerKeepUserSelection && !preserveSelection){
    let selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
  }
}
function isNotSpeechElement(element){
  if(element instanceof HTMLElement){
    switch(element.tagName){
    case "SCRIPT":
    case "STYLE":
    case "NOSCRIPT":
    case "IFRAME":
    case "META":
    case "IMG":
      return true;
      break;
    default:
      break;
    }
  }
  return false;
}

function extractElement(element){
  if(isNotSpeechElement(element)){
    return [];
  }
  if(element.childNodes.length <= 0){
    var text = "";
    if(element.nodeType == Node.TEXT_NODE){
      text = element.textContent;
    }else{
      text = element.innerText;
    }
    if(!text /*|| text.trim().length <= 0*/){
      return [];
    }
    return [{"element": element, "text": text}];
  }
  var elementArray = [];
  for(var i = 0; i < element.childNodes.length; i++){
    let childNode = element.childNodes[i];
    elementArray = elementArray.concat(extractElement(childNode))
  }
  return elementArray;
}

function HideOtherElements(rootElement, elementArray) {
    for(var i = 0; i < elementArray.length; i++) {
        const element = elementArray[i].element;
        if(rootElement === element){
            return true;
        }
    }
    
    var hit = false;
    for(var i = 0; i < rootElement.childNodes.length; i++) {
        const childNode = rootElement.childNodes[i];
        const result = HideOtherElements(childNode, elementArray);
        if(result){ hit = true; }
    }
    if(hit){ return true; }
    if(rootElement.style) {
        if(rootElement.style.cssText) {
            rootElement.style.cssText += "display: none !important;";
        }else{
            rootElement.style.cssText += "display: none !important;";
        }
    }
    return false
}

function extractElementForPageElementArray(pageElementArray){
  var elementArray = [];
  for(var i = 0; i < pageElementArray.snapshotLength; i++){
    let element = pageElementArray.snapshotItem(i);
    elementArray = elementArray.concat(extractElement(element));
  }
  return elementArray;
}

// [{"element":, "text":}, ...] の配列の text の文字を index として、
// index (0 起点) で示される element の何文字目であるかを返す({"element":, "text":, "index":})
// 見つからなければ undefined が返ります
function SearchElementFromIndex(elementArray, index){
  var i = 0;
  for(var i = 0; i < elementArray.length && index >= 0; i++){
    let data = elementArray[i];
    let element = data["element"];
    let text = data["text"];
    let textLength = text.length;
    if(index < textLength){
      return {"element": element, "text": text, "index": index}
    }
    index -= textLength;
  }
  return undefined
}

function isElementInRange(element, range) {
    let elementRange = new Range();
    elementRange.selectNode(element);
    // elementRange の開始点と終了点を es, ee
    // range の開始点と終了点を rs, re
    // とした場合、範囲外なのは ee < rs, re < es であるのでそう比較する
    // 参考: https://lab.syncer.jp/Web/API_Interface/Reference/IDL/Range/compareBoundaryPoints/
    if(elementRange.compareBoundaryPoints(Range.END_TO_START, range) > 0 ||
       elementRange.compareBoundaryPoints(Range.START_TO_END, range) < 0) { return false; }
    return true;
}

// elementArray から range で示された範囲を検索する。
// 返り値としては、
/*
 {
    elementArray: [element],
    prevElementArray: [element],
    afterElementArray: [element],
    startIndex: int,
    endIndex: int,
 }
 */
// となる。
// element は与えられた elementArray の一要素と同じで、
// startIndex は、range の先頭位置が、与えられた elementArray の最初の文字からの何文字目に当たるかの数
// endIndex は、range の末尾が、与えられた elementArray の最初の文字からの何文字目に当たるかの数
// であり、発見できなかったり何らかの問題があった場合は undefined が返る。
function SplitElementFromSelection(elementArray, range){
    var resultArray = [];
    var prevArray = [];
    var afterArray = [];
    var isHit = false;
    var index = 0;
    var startIndex = 0;
    var endIndex = 0;
    for(var i = 0; i < elementArray.length; i++){
        let data = elementArray[i];
        let element = data["element"];
        let text = data["text"];
      
        let elementRange = new Range();
        elementRange.selectNode(element);
        
        // element が範囲外である場合
        if(elementRange.compareBoundaryPoints(Range.END_TO_START, range) > 0 ||
            elementRange.compareBoundaryPoints(Range.START_TO_END, range) < 0){
            if(isHit){
                afterArray.push(data);
            }else{
                index += text.length;
                prevArray.push(data);
            }
            continue;
        }
        // ここに来るのは範囲内の場合なのでもう少し詳しく確認する
        if(isHit == false /*elementRange.compareBoundaryPoints(Range.START_TO_START, range) < 0*/){
            // 範囲内になった最初のelement
            isHit = true;
            if(range.startContainer === element) {
                /// range.startOffset が range で指定された element なら startOffset を信用して良い
                startIndex = index + range.startOffset;
            }else{
                startIndex = index;
            }
        }
        if(endIndex == 0 && elementRange.compareBoundaryPoints(Range.END_TO_END, range) >= 0){
            // 範囲内になる最後のelment
            if(range.endContainer === element) {
                endIndex = index + range.endOffset;
            }else{
                endIndex = index + text.length;
            }
        }
        index += text.length;
        resultArray.push(data);
    }
    if(resultArray.length <= 0){
        return undefined;
    }
    //console.log({elementArray: resultArray.length, startIndex: startIndex, endIndex: endIndex, prevElementArray: prevArray.length, afterElementArray: afterArray.length});
    return {elementArray: resultArray, startIndex: startIndex, endIndex: endIndex, prevElementArray: prevArray, afterElementArray: afterArray};
}

// [{"element":, "text":}, ...] の配列の text の文字を、全部組み合わせた文字列を取得します
// index は最初のelementでのオフセットになります
function GenerateWholeText(elementArray, index){
  var text = "";
  elementArray.forEach(function(data){
    if(data["text"].length >= index){
      text += data["text"].slice(index);
      index = 0;
    }else{
      index -= data["text"].length;
    }
  });
  return text;
}
function SelectionRangeToIndex(range){
    let speechTarget = SplitElementFromSelection(elementArray, range);
    if(speechTarget){
        return { startIndex: speechTarget.startIndex, endIndex: speechTarget.endIndex };
    }
    return undefined;
}
function GetSelectedIndex(){
  let selection = window.getSelection();
  var index = -1;
  if(selection.rangeCount > 0){
    let result = SelectionRangeToIndex(selection.getRangeAt(0));
    return result.startIndex;
  }else{
    index = 0;
  }
  return index;
}
function GetSelectedRange(){
  let selection = window.getSelection();
  var index = -1;
  var length = -1;
  if(selection.rangeCount > 0){
    return SelectionRangeToIndex(selection.getRangeAt(0));
  }
  return null;
}
function GetSelectedString(){
    const selection = window.getSelection();
    if(selection){
        return selection.toString();
    }
    return undefined;
}

function HighlightFromIndex(index, length, preserveSelection = false){
    // index がコンテンツの最大文字数以上になってると undefined を返すのが通常の動作なのだけれど、
    // 内部データ的に index が最大文字数と同じ値かそれ以上になる事があるぽい？ので
    // 怪しく 最大文字数 - 1 にまるめてしまいます(´・ω・`)
    let textLength = novelSpeakerSectionTextLength ?? GenerateWholeText(elementArray, 0).length;
    if(textLength && index >= textLength) {
      index = textLength - 1;
    }
    let elementData = SearchElementFromIndex(elementArray, index);
    if(elementData){
      HighlightSpeechSentence(elementData.element, elementData.text, elementData.index, length, preserveSelection);
    }
}

function EnableSelection(){
  let input = document.getElementById("focusInput");
  input.selectionStart = 0;
  input.selectionEnd = 1;
  //document.getElementById("focusInput").focus();
  if(elementArray.length >= 1) {
    let element = elementArray[0].element;
    let range = document.createRange();
    range.selectNode(element);
    let selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    return "OK";
  }
  return "NG";
}

function CreateElementArray(SiteInfoArray){
    if(SiteInfoArray === undefined) {
        SiteInfoArray = [{"data":{url:".*", pageElement:"//body", title:"//title", nextLink:"", author:"", firstPageLink:"", tag:""}}];
    }
    //console.log("CreateElementArray with SiteInfo: " + JSON.stringify(SiteInfoArray));
    for(let i = 0; i < SiteInfoArray.length; i++){
        let siteInfo = SiteInfoArray[i];
        let pageElementArray = GetPageElementArray(siteInfo);
        if(pageElementArray){
            window.novelSpeakerPageSearchRoots = [];
            for (let j = 0; j < pageElementArray.snapshotLength; j++) window.novelSpeakerPageSearchRoots.push(pageElementArray.snapshotItem(j));
            return extractElementForPageElementArray(pageElementArray);
        }
    }
    return undefined;
}

function GetCurrentDisplayLocation(xRatio, yRatio) {
    const x = window.innerWidth * xRatio;
    const y = window.innerHeight * yRatio;
    const range = document.caretRangeFromPoint(x, y);
    if(range) {
        const indexDic = SelectionRangeToIndex(range);
        if("startIndex" in indexDic) {
            return indexDic.startIndex;
        }
    }
    return undefined;
}

var elementArray = CreateElementArray();
const novelSpeakerSectionTextLength = document.body.hasAttribute('data-ns-section-snap')
    ? elementArray.reduce((length, item) => length + item.text.length, 0) : undefined;
"OK";

// 生成本文の可視位置を保存する。保存済み発話位置/selectionとは別の一時アンカー。
function GetReaderVisibleAnchor(reuseSectionAnchor = false) {
    if (!document.body.classList.contains('NovelSpeakerBody')) return null;
    const vertical = getComputedStyle(document.body).writingMode.startsWith('vertical');
    if (reuseSectionAnchor && NovelSpeakerSectionSnap.enabled) {
        const index = NovelSpeakerSectionSnap.retainedAnchor();
        const rect = index !== null ? ReaderCharacterRect(index) : null;
        if (rect?.width > 0 && rect.height > 0) return {index, xRatio: 0, yRatio: 0, vertical: 1, sectionSnap: 1};
    } else if (reuseSectionAnchor && vertical) {
        const anchor = NovelSpeakerVerticalPosition.retained();
        const rect = anchor ? ReaderCharacterRect(anchor.index) : null;
        if (rect?.width > 0 && rect.height > 0) return anchor;
    }
    let index = 0;
    for (const data of elementArray) {
        const node = data.element, text = data.text;
        if (node.nodeType === Node.TEXT_NODE) {
            const whole = document.createRange(); whole.selectNodeContents(node);
            const box = whole.getBoundingClientRect();
            if (box.right > 0 && box.bottom > 0 && box.left < innerWidth && box.top < innerHeight) {
                for (let i = 0; i < text.length; i++) {
                    if (!text[i].trim()) continue;
                    const range = document.createRange(); range.setStart(node, i); range.setEnd(node, i + 1);
                    const rect = range.getBoundingClientRect();
                    if (rect.width > 0 && rect.height > 0 && rect.left >= 0 && rect.top >= 0 && rect.right <= innerWidth && rect.bottom <= innerHeight) {
                        return {index: index + i, xRatio: rect.left / innerWidth, yRatio: rect.top / innerHeight, vertical: vertical ? 1 : 0, sectionSnap: NovelSpeakerSectionSnap.enabled ? 1 : 0};
                    }
                }
            }
        }
        index += text.length;
    }
    return null;
}

function ReaderCharacterRect(index) {
    const data = SearchElementFromIndex(elementArray, index);
    if (!data || !data.element.isConnected || data.element.nodeType !== Node.TEXT_NODE || data.index >= data.text.length) return null;
    const range = document.createRange(); range.setStart(data.element, data.index); range.setEnd(data.element, data.index + 1);
    return range.getBoundingClientRect();
}

function GetReaderAnchorRect(index) {
    const rect = ReaderCharacterRect(index);
    return rect ? {x: rect.left, y: rect.top} : null;
}

// Keep vertical-rl Range geometry and scrolling on the same side of WKWebView.
const NovelSpeakerVerticalPosition = (() => {
    let saved = null, cancel = null;
    function retained() {
        if (saved && Math.abs(scrollX - saved.x) <= 1 &&
            innerWidth === saved.width && innerHeight === saved.height) return saved.anchor;
        saved = null;
        return null;
    }
    function restore(index, xRatio, retain) {
        cancel?.();
        saved = null;
        return new Promise(resolve => {
            let frame = 0, count = 0, stable = 0, previous = null;
            const finish = () => {
                cancelAnimationFrame(frame);
                clearTimeout(timeout);
                cancel = null;
                resolve();
            };
            const timeout = setTimeout(finish, 350);
            cancel = finish;
            function place() {
                const rect = ReaderCharacterRect(index);
                if (!rect) { finish(); return; }
                const scroller = document.scrollingElement;
                const min = Math.min(0, scroller.clientWidth - scroller.scrollWidth);
                const requested = scrollX + rect.left - xRatio * innerWidth;
                const target = Math.max(min, Math.min(0, requested));
                const geometry = [innerWidth, innerHeight, scroller.scrollWidth, target];
                const same = previous && geometry.every((value, i) => Math.abs(value - previous[i]) <= 1);
                const atTarget = Math.abs(scrollX - target) <= 1;
                stable = same && atTarget ? stable + 1 : 0;
                if (!atTarget) window.scrollTo({left: target, top: scrollY, behavior: 'instant'});
                previous = geometry;
                if (stable >= 3 || ++count >= 12) {
                    if (retain) saved = {x: scrollX, width: innerWidth, height: innerHeight,
                        anchor: {index, xRatio, yRatio: 0, vertical: 1, sectionSnap: 0}};
                    finish();
                } else {
                    frame = requestAnimationFrame(place);
                }
            }
            frame = requestAnimationFrame(place);
        });
    }
    function cancelForInput() { cancel?.(); saved = null; }
    window.addEventListener('touchstart', cancelForInput, {passive: true});
    window.addEventListener('wheel', cancelForInput, {passive: true});
    return {restore, retained};
})();

// Multicolumn fragments do not expose snap targets. Put inert targets at
// their computed pitch, outside the body so search and speech never see them.
const NovelSpeakerSectionSnap = (function () {
    const enabled = document.body.hasAttribute('data-ns-section-snap');
    if (!enabled) return { enabled };
    const root = document.documentElement, scroller = document.scrollingElement;
    const markers = document.createElement('div');
    markers.setAttribute('aria-hidden', 'true');
    markers.style.cssText = 'position:absolute;right:0;top:0;width:0;height:0;pointer-events:none;';
    root.appendChild(markers);
    let pitch = 0, visible = 2, last = 0, width = 0, height = 0, bodyHeight = 0;
    let speechTarget = null, speechFrame = 0;
    let layoutAnchor = null;
    const snapClass = 'NovelSpeakerSectionSnapReady';
    const speechScrollDuration = 280; // 目で追える長さにする(ms)。
    const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)');
    function cancelSpeechScroll() {
        if (speechTarget === null) return;
        speechTarget = null;
        cancelAnimationFrame(speechFrame);
        root.classList.add(snapClass);
    }
    function settleSpeechScroll() {
        if (speechTarget !== null) jump(Math.round(scrollY / pitch));
    }
    function refresh() {
        if (innerHeight <= 1) return;
        const css = getComputedStyle(document.body);
        const count = Number(css.columnCount) || 2;
        const newBodyHeight = parseFloat(css.height);
        const step = (newBodyHeight + (parseFloat(css.columnGap) || 0)) / count;
        if (!Number.isFinite(step) || step <= 1) return;
        if (width === innerWidth && height === innerHeight && step === pitch && count === visible && bodyHeight === newBodyHeight) return;
        const previousY = scrollY, wasAnimating = speechTarget !== null;
        // WKWebView may deliver the new viewport before its 100dvh body has
        // reflowed. Keep the logical position for that second geometry change.
        const anchor = layoutAnchor && !wasAnimating &&
            (layoutAnchor.awaitingReflow || Math.abs(previousY - layoutAnchor.top) <= 1) ? layoutAnchor : null;
        width = innerWidth; height = innerHeight; bodyHeight = newBodyHeight;
        cancelSpeechScroll();
        pitch = step; visible = count;
        root.classList.remove(snapClass);
        markers.replaceChildren();
        const overflow = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
        last = Math.max(0, Math.ceil((overflow - 1) / pitch));
        const nodes = document.createDocumentFragment();
        for (let i = 0; i <= last; i++) {
            const mark = document.createElement('i');
            mark.className = 'novelSpeakerSnapPoint';
            mark.style.top = (i * pitch) + 'px';
            nodes.appendChild(mark);
        }
        if (last) {
            // Reserve the rest of the last visible screen when its text is short.
            const end = document.createElement('i');
            end.style.cssText = 'position:absolute;right:0;width:1px;height:1px;top:' + (last * pitch + scroller.clientHeight - 1) + 'px;';
            nodes.appendChild(end);
        }
        markers.appendChild(nodes);
        root.classList.add(snapClass);
        if (anchor) {
            placeLeading(anchor.index, true);
        } else {
            layoutAnchor = null;
            if (previousY > 0 || wasAnimating) jump(Math.round(previousY / pitch));
        }
    }
    function jump(index, smooth = false) {
        if (pitch <= 0) return;
        const target = Math.max(0, Math.min(last, index)) * pitch;
        const from = scrollY;
        if (!smooth || reducedMotion.matches || Math.abs(target - from) < 1) {
            cancelSpeechScroll();
            window.scrollTo({left: 0, top: target, behavior: 'instant'});
            return;
        }
        // WKWebView can snap straight to the destination with native smooth
        // scrolling. Pause snapping only while drawing the speech transition.
        if (speechTarget !== null) cancelAnimationFrame(speechFrame);
        speechTarget = target;
        root.classList.remove(snapClass);
        const started = performance.now();
        function paint(now) {
            const progress = Math.max(0, Math.min(1, (now - started) / speechScrollDuration));
            const eased = 1 - (1 - progress) ** 3;
            window.scrollTo({left: 0, top: from + (target - from) * eased, behavior: 'instant'});
            if (progress < 1) speechFrame = requestAnimationFrame(paint);
            else cancelSpeechScroll();
        }
        speechFrame = requestAnimationFrame(paint);
    }
    function reveal(rect, preferLeadingSection = false) {
        if (!rect || !rect.width || !rect.height) return;
        const documentY = scrollY + rect.top + rect.height / 2;
        if (width !== innerWidth || height !== innerHeight || pitch <= 0) refresh();
        if (pitch <= 0) return;
        const leading = Math.round(scrollY / pitch);
        const section = Math.max(0, Math.floor(documentY / pitch));
        if (preferLeadingSection) {
            // Keep the following section available to read ahead. Do not add
            // a blank section at the end just to put the last one at the top.
            const target = Math.min(section, last);
            // Compare to the destination while the viewport is in motion, not
            // to an intermediate offset on every spoken-range callback.
            const destination = speechTarget === null ? leading : Math.round(speechTarget / pitch);
            if (target !== destination) jump(target, true);
        } else {
            if (section < leading) jump(section);
            else if (section >= leading + visible) jump(section - visible + 1);
            else settleSpeechScroll();
        }
    }
    function restoreLeading(index, retainAnchor = false) {
        refresh();
        placeLeading(index, retainAnchor);
    }
    function placeLeading(index, retainAnchor) {
        if (pitch <= 0) return;
        if (retainAnchor && Math.abs(bodyHeight - height) > 1) {
            layoutAnchor = {index, top: scrollY, width, height, pitch, awaitingReflow: true};
            return;
        }
        const rect = ReaderCharacterRect(index);
        if (!rect || !rect.width || !rect.height) return;
        // 全画面切り替え・回転では、単に見えるだけでなく元の先頭文字がある段を上に戻す。
        const section = Math.max(0, Math.min(last, Math.floor((scrollY + rect.top + rect.height / 2) / pitch)));
        jump(section);
        layoutAnchor = retainAnchor ? {index, top: section * pitch, width, height, pitch} : null;
    }
    function retainedAnchor() {
        // 同じ段にいる間は、版面の変化で見えた別の先頭文字を次の基準にしない。
        if (layoutAnchor && speechTarget === null &&
            layoutAnchor.width === innerWidth && layoutAnchor.height === innerHeight &&
            layoutAnchor.pitch === pitch && (layoutAnchor.awaitingReflow || Math.abs(scrollY - layoutAnchor.top) <= 1)) {
            return layoutAnchor.index;
        }
        layoutAnchor = null;
        return null;
    }
    function beginManualScroll() {
        if (layoutAnchor?.awaitingReflow) layoutAnchor = null;
        cancelSpeechScroll();
    }
    window.addEventListener('touchstart', beginManualScroll, {passive: true});
    window.addEventListener('wheel', beginManualScroll, {passive: true});
    window.addEventListener('resize', refresh);
    // In WKWebView, the viewport event and reflow of the multicolumn body
    // can arrive in different frames (notably while rotating).
    if (window.ResizeObserver) new ResizeObserver(refresh).observe(document.body);
    refresh();
    return { enabled, reveal, restoreLeading, retainedAnchor, settleSpeechScroll };
}());

// Page search owns DOM Ranges, never speech-text offsets. It leaves text nodes and selection intact.
var NovelSpeakerPageSearch = (function () {
    var state = null;
    function connected(range) { return range.startContainer.isConnected && range.endContainer.isConnected; }
    function result() { return state ? { count: state.matches.length, position: state.index + 1, edge: state.edge } : null; }
    function rangeFor(match) {
        var segments = match.channel.segments;
        function segmentAt(offset) {
            var lo = 0, hi = segments.length;
            while (lo < hi) { var mid = (lo + hi) >>> 1; if (segments[mid].end <= offset) lo = mid + 1; else hi = mid; }
            return segments[lo];
        }
        var first = segmentAt(match.start), last = segmentAt(match.end - 1);
        if (!first || !last || !first.node.isConnected || !last.node.isConnected) return null;
        var range = document.createRange();
        range.setStart(first.node, Math.max(0, match.start - first.start));
        range.setEnd(last.node, Math.min(last.node.length, match.end - last.start));
        return range;
    }
    function scrollImmediately(x, y, relative) {
        // Generated HTML has * { scroll-behavior:smooth }. Search/restore must not leave
        // a previous animation moving the viewport after the next result or after close.
        var elements = [document.documentElement, document.body];
        var saved = elements.map(function (element) { return { value: element.style.getPropertyValue('scroll-behavior'), priority: element.style.getPropertyPriority('scroll-behavior'), hadStyle: element.hasAttribute('style') }; });
        elements.forEach(function (element) { element.style.setProperty('scroll-behavior', 'auto', 'important'); });
        try {
            getComputedStyle(document.scrollingElement || document.documentElement).scrollBehavior;
            var options = { left: x, top: y, behavior: 'instant' };
            try { if (relative) window.scrollBy(options); else window.scrollTo(options); }
            catch (_) { options.behavior = 'auto'; if (relative) window.scrollBy(options); else window.scrollTo(options); }
        } finally {
            elements.forEach(function (element, i) {
                var old = saved[i];
                if (old.value) element.style.setProperty('scroll-behavior', old.value, old.priority); else element.style.removeProperty('scroll-behavior');
                if (!old.hadStyle && !element.style.length) element.removeAttribute('style');
            });
        }
    }
    function searchViewport() {
        // Range rectangles use layout-viewport coordinates. On raw HTML
        // without a viewport meta tag, WebKit may show only a scaled subset.
        var visual = window.visualViewport;
        if (visual && visual.width > 0 && visual.height > 0) {
            return { left: visual.offsetLeft, top: visual.offsetTop, width: visual.width, height: visual.height };
        }
        return { left: 0, top: 0, width: innerWidth, height: innerHeight };
    }
    function fitsViewport(rect, view) {
        return rect.right > view.left && rect.left < view.left + view.width &&
               rect.bottom > view.top && rect.top < view.top + view.height;
    }
    function render() {
        if (!state) return;
        state.overlay.replaceChildren();
        if (state.dirty) return;
        var match = state.matches[state.index], range = match && rangeFor(match);
        if (!range) return;
        var origin = state.overlay.getBoundingClientRect();
        Array.from(range.getClientRects()).forEach(function (rect) {
            if (!rect.width || !rect.height) return;
            var mark = document.createElement('span');
            mark.style.cssText = 'position:absolute;border-radius:2px;background:rgba(255,180,0,.40);outline:1px solid rgba(190,100,0,.8);';
            mark.style.left = (rect.left - origin.left) + 'px'; mark.style.top = (rect.top - origin.top) + 'px';
            mark.style.width = rect.width + 'px'; mark.style.height = rect.height + 'px';
            state.overlay.appendChild(mark);
        });
    }
    function scheduleRender() {
        var current = state;
        if (!current || current.frame || current.postScrollFrame) return;
        current.frame = requestAnimationFrame(function () {
            if (state !== current) return;
            current.frame = 0;
            if (!current.postScrollFrame) render();
        });
    }
    function cancelPostScrollRender(current) {
        current.renderRevision++;
        if (current.postScrollFrame) cancelAnimationFrame(current.postScrollFrame);
        current.postScrollFrame = 0;
    }
    function repaintAfterScroll(current) {
        var revision = current.renderRevision, frame = 0;
        current.mayCorrectScroll = true;
        // WKWebView can move the viewport on the other axis after a jump.
        // Correct at most once for the explicit search action, never when
        // repainting after an ordinary user scroll.
        function repaint() {
            if (state !== current || current.renderRevision !== revision) return;
            var correcting = false;
            if (++frame > 1 && frame < 4 && current.mayCorrectScroll) {
                var hit = current.matches[current.index], range = hit && rangeFor(hit);
                var rects = range ? Array.from(range.getClientRects()).filter(function (r) { return r.width && r.height; }) : [];
                var view = searchViewport(), rect = rects[0], scroller = document.scrollingElement;
                if (rect && scroller && !rects.some(function (r) { return fitsViewport(r, view); })) {
                    var dx = (scrollX || scroller.scrollWidth > view.width + 1) &&
                        (rect.right <= view.left || rect.left >= view.left + view.width) ? rect.left - view.left - view.width * .3 : 0;
                    var dy = (scrollY || scroller.scrollHeight > view.height + 1) &&
                        (rect.bottom <= view.top || rect.top >= view.top + view.height) ? rect.top - view.top - view.height * .3 : 0;
                    current.mayCorrectScroll = false;
                    if (NovelSpeakerSectionSnap.enabled) { NovelSpeakerSectionSnap.reveal(rect); correcting = true; }
                    else if (dx || dy) { scrollImmediately(dx, dy, true); correcting = true; }
                }
            }
            if (frame > 1 && !correcting) render();
            current.postScrollFrame = frame < 4 ? requestAnimationFrame(repaint) : 0;
        }
        current.postScrollFrame = requestAnimationFrame(repaint);
    }
    function userScrollIntent() {
        if (state) state.mayCorrectScroll = false;
    }
    function buildChannels() {
        var roots = window.novelSpeakerPageSearchRoots || [];
        var allowed = new Set();
        roots.filter(function (root) { return root.isConnected; }).forEach(function (root) {
            extractElement(root).forEach(function (item) { allowed.add(item.element); });
        });
        var channels = [{ text: '', segments: [] }], main = channels[0], ruby = new Map(), hidden = new WeakMap();
        function invisible(element) {
            if (!element || element === document.documentElement) return false;
            if (hidden.has(element)) return hidden.get(element);
            var css = getComputedStyle(element);
            var value = /^(SCRIPT|STYLE|NOSCRIPT|IFRAME|CANVAS|RP)$/.test(element.tagName) || css.display === 'none' || css.visibility === 'hidden' || invisible(element.parentElement);
            hidden.set(element, value); return value;
        }
        function append(channel, node) {
            var text = node.data;
            if (!text.length) return;
            var start = channel.text.length; channel.text += text;
            channel.segments.push({ start: start, end: channel.text.length, node: node });
        }
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
        var node, lineBreak = false;
        while ((node = walker.nextNode())) {
            if (state.overlay.contains(node)) continue;
            if (node.nodeType === Node.ELEMENT_NODE) {
                if (node.tagName === 'BR' || /^(P|DIV|LI|H[1-6]|SECTION|ARTICLE|BLOCKQUOTE)$/.test(node.tagName)) lineBreak = true;
                continue;
            }
            if (!allowed.has(node) || invisible(node.parentElement)) continue;
            var rt = node.parentElement.closest('rt');
            if (rt) {
                if (!ruby.has(rt)) { var channel = { text: '', segments: [] }; ruby.set(rt, channel); channels.push(channel); }
                append(ruby.get(rt), node); continue;
            }
            if (lineBreak && main.text.length && !main.text.endsWith('\n')) main.text += '\n';
            lineBreak = false; append(main, node);
        }
        return channels;
    }
    function begin(session) {
        if (state) end(state.session);
        NovelSpeakerSectionSnap.settleSpeechScroll?.();
        var selection = window.getSelection(), saved = [];
        if (selection) for (var i = 0; i < selection.rangeCount; i++) saved.push(selection.getRangeAt(i).cloneRange());
        var overlay = document.createElement('div'); overlay.setAttribute('data-novelspeaker-page-search', '');
        overlay.style.cssText = 'position:fixed;inset:0;pointer-events:none;user-select:none;z-index:2147483600;';
        overlay.setAttribute('aria-hidden', 'true'); document.documentElement.appendChild(overlay);
        state = { session: session, overlay: overlay, saved: saved, cursor: saved[0] || null, x: scrollX, y: scrollY, matches: [], index: -1, query: null, dirty: true, frame: 0, postScrollFrame: 0, renderRevision: 0, edge: false,
            speechVisibility: typeof highligtElement === 'undefined' ? '' : highligtElement.style.visibility };
        if (typeof highligtElement !== 'undefined') highligtElement.style.visibility = 'hidden';
        state.observer = new MutationObserver(function (records) {
            if (state && records.some(function (record) { return !state.overlay.contains(record.target); })) {
                state.dirty = true;
                cancelPostScrollRender(state);
                state.overlay.replaceChildren();
            }
        });
        state.observer.observe(document.body, { childList: true, characterData: true, subtree: true });
        window.addEventListener('scroll', scheduleRender, true); window.addEventListener('resize', scheduleRender);
        window.addEventListener('touchstart', userScrollIntent, {capture: true, passive: true});
        window.addEventListener('wheel', userScrollIntent, {capture: true, passive: true});
        return result();
    }
    function search(session, query, direction) {
        if (!state || state.session !== session) return null;
        var changed = state.query !== query || state.dirty;
        if (changed) {
            if (state.dirty) state.channels = buildChannels();
            state.query = query; state.dirty = false; state.matches = []; state.index = -1;
            if (query.length) state.channels.forEach(function (channel) {
                var offset = 0, found;
                while ((found = channel.text.indexOf(query, offset)) !== -1) {
                    state.matches.push({ channel: channel, start: found, end: found + query.length }); offset = found + 1;
                }
            });
            state.matches.sort(function (a, b) { return rangeFor(a).compareBoundaryPoints(Range.START_TO_START, rangeFor(b)); });
        }
        state.edge = false;
        if (!query.length || !state.matches.length) { cancelPostScrollRender(state); render(); return result(); }
        var candidate;
        if (changed || state.index < 0) {
            var anchor = state.cursor, candidates = state.matches.map(function (_, i) { return i; });
            if (direction < 0) candidates.reverse();
            candidate = candidates.find(function (i) { return !anchor || !connected(anchor) || (direction > 0 ? rangeFor(state.matches[i]).compareBoundaryPoints(Range.START_TO_START, anchor) > 0 : rangeFor(state.matches[i]).compareBoundaryPoints(Range.START_TO_START, anchor) < 0); });
        } else candidate = state.index + (direction < 0 ? -1 : 1);
        if (candidate === undefined || candidate < 0 || candidate >= state.matches.length) { state.edge = true; return result(); }
        state.index = candidate;
        var range = rangeFor(state.matches[state.index]), rect = range.getClientRects()[0];
        state.cursor = range.cloneRange();
        cancelPostScrollRender(state);
        if (rect) {
            var view = searchViewport();
            var dx = rect.left < view.left || rect.right > view.left + view.width ? rect.left - view.left - view.width * .3 : 0;
            var dy = rect.top < view.top || rect.bottom > view.top + view.height ? rect.top - view.top - view.height * .3 : 0;
            if (dx || dy) {
                state.overlay.replaceChildren();
                if (NovelSpeakerSectionSnap.enabled) NovelSpeakerSectionSnap.reveal(rect);
                else scrollImmediately(dx, dy, true);
                repaintAfterScroll(state);
                return result();
            }
        }
        render(); return result();
    }
    function clear(session) {
        if (!state || state.session !== session) return null;
        cancelPostScrollRender(state);
        state.query = null; state.matches = []; state.index = -1; state.edge = false; render(); return result();
    }
    function end(session) {
        if (!state || state.session !== session) return null;
        var old = state; state = null; old.observer.disconnect();
        if (old.frame) cancelAnimationFrame(old.frame);
        cancelPostScrollRender(old);
        window.removeEventListener('scroll', scheduleRender, true); window.removeEventListener('resize', scheduleRender);
        window.removeEventListener('touchstart', userScrollIntent, true);
        window.removeEventListener('wheel', userScrollIntent, true);
        old.overlay.remove();
        if (typeof highligtElement !== 'undefined') highligtElement.style.visibility = old.speechVisibility;
        var selection = window.getSelection();
        if (selection) { selection.removeAllRanges(); old.saved.filter(connected).forEach(function (r) { selection.addRange(r); }); }
        scrollImmediately(old.x, old.y, false); return { closed: true };
    }
    return { begin: begin, search: search, clear: clear, end: end, isActive: function () { return state !== null; } };
})();

// Color ranges refer to the saved source text, not the flattened ruby/line break text.
// Never replace body nodes: speech, search and user selection keep live DOM Ranges.
const novelSpeakerAudioHighlightPrefix = "ns-audio-";
let novelSpeakerAudioHighlightNames = [];
let novelSpeakerAudioSourceRuns;
function ApplyNovelSpeakerAudioColors(documentID, marks) {
    if (document.body?.dataset.nsAudioDocument !== documentID || !window.CSS?.highlights || !window.Highlight) return false;
    for (const name of novelSpeakerAudioHighlightNames) CSS.highlights.delete(name);
    novelSpeakerAudioHighlightNames = [];
    let style = document.getElementById("ns-audio-colors");
    if (!marks.length) { style?.remove(); return true; }

    novelSpeakerAudioSourceRuns ??= Array.from(document.body.querySelectorAll("[data-ns-source]"), element => {
        const [start, length, padding] = element.dataset.nsSource.split(":").map(Number);
        const node = element.firstChild;
        return node?.nodeType === Node.TEXT_NODE && node.length >= length + padding
            ? { start, end: start + length, padding, node } : null;
    }).filter(Boolean);
    const byStyle = new Map();
    let firstRun = 0;
    for (const {start, length, color, foreground} of marks) {
        if (!/^rgba\([0-9., ]+\)$/.test(color) || length <= 0) continue;
        const end = start + length;
        while (firstRun < novelSpeakerAudioSourceRuns.length && novelSpeakerAudioSourceRuns[firstRun].end <= start) firstRun++;
        for (let i = firstRun; i < novelSpeakerAudioSourceRuns.length; i++) {
            const run = novelSpeakerAudioSourceRuns[i];
            if (run.start >= end) break;
            const range = new Range();
            range.setStart(run.node, run.padding + Math.max(start, run.start) - run.start);
            range.setEnd(run.node, run.padding + Math.min(end, run.end) - run.start);
            const key = (foreground ? "color:" : "background-color:") + color;
            if (!byStyle.has(key)) {
                const highlight = new Highlight();
                if (foreground) highlight.priority = 1;
                byStyle.set(key, highlight);
            }
            byStyle.get(key).add(range);
        }
    }
    const rules = [];
    for (const [declaration, highlight] of byStyle) {
        const name = novelSpeakerAudioHighlightPrefix + rules.length;
        CSS.highlights.set(name, highlight);
        novelSpeakerAudioHighlightNames.push(name);
        rules.push("::highlight(" + name + ") { " + declaration + "; }");
    }
    if (!style) {
        style = document.createElement("style");
        style.id = "ns-audio-colors";
        document.head.appendChild(style);
    }
    style.textContent = rules.join("\n");
    return true;
}
"OK";
