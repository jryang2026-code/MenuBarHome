let domMorphEpoch = 0;
let domMorphDepth = 0;

export function getDomMorphEpoch(): number {
  return domMorphEpoch;
}

export function parseSingleElement(html: string): Element | null {
  const template = document.createElement("template");
  template.innerHTML = html.trim();
  return template.content.firstElementChild;
}

export function hasMatchingDomShape(current: Node, desired: Node): boolean {
  if (current.nodeType !== desired.nodeType) return false;
  if (current.nodeType === 3) return true;
  if (current.nodeType !== 1) return current.isEqualNode(desired);
  const currentElement = current as Element;
  const desiredElement = desired as Element;
  const currentTag = currentElement.tagName.toUpperCase();
  if (currentTag !== desiredElement.tagName.toUpperCase()) return false;
  if (currentTag === "SVG") return true;
  const currentChildren = current.childNodes;
  const desiredChildren = desired.childNodes;
  const len = currentChildren.length;
  if (len !== desiredChildren.length) return false;
  for (let i = 0; i < len; i += 1) {
    if (!hasMatchingDomShape(currentChildren[i]!, desiredChildren[i]!)) return false;
  }
  return true;
}

export function syncSvgElement(current: Element, desired: Element): void {
  const cChildren = current.childNodes;
  const dChildren = desired.childNodes;
  const len = cChildren.length;
  if (len === dChildren.length && len <= 12) {
    let identical = true;
    for (let i = 0; i < len; i += 1) {
      const c = cChildren[i]!;
      const d = dChildren[i]!;
      if (c.nodeType !== d.nodeType) {
        identical = false;
        break;
      }
      if (c.nodeType === 3) {
        if (c.nodeValue !== d.nodeValue) {
          identical = false;
          break;
        }
        continue;
      }
      if (c.nodeType !== 1) {
        identical = false;
        break;
      }
      const cEl = c as Element;
      const dEl = d as Element;
      if (cEl.tagName !== dEl.tagName || cEl.childNodes.length !== 0 || dEl.childNodes.length !== 0) {
        identical = false;
        break;
      }
      const cAttrs = cEl.attributes;
      const dAttrs = dEl.attributes;
      if (cAttrs.length !== dAttrs.length) {
        identical = false;
        break;
      }
      for (let j = 0; j < dAttrs.length; j += 1) {
        const attr = dAttrs[j]!;
        if (cEl.getAttribute(attr.name) !== attr.value) {
          identical = false;
          break;
        }
      }
      if (!identical) break;
    }
    if (identical) return;
  }
  if (current.innerHTML !== desired.innerHTML) {
    current.innerHTML = desired.innerHTML;
  }
}

export function morphMatchingDom(current: Node, desired: Node): void {
  domMorphDepth += 1;
  if (domMorphDepth === 1) domMorphEpoch += 1;
  try {
    if (current.nodeType === 3) {
      if (current.nodeValue !== desired.nodeValue) current.nodeValue = desired.nodeValue;
      return;
    }
    if (current.nodeType !== 1) return;
    const currentElement = current as Element;
    const desiredElement = desired as Element;
    const tag = currentElement.tagName.toUpperCase();
    const isDraftOwner =
      currentElement === currentElement.ownerDocument.activeElement &&
      (tag === "INPUT" || tag === "TEXTAREA") &&
      inputKeepsDraft(currentElement as HTMLInputElement | HTMLTextAreaElement);
    const currentAttrs = currentElement.attributes;
    for (let i = currentAttrs.length - 1; i >= 0; i -= 1) {
      const attr = currentAttrs[i]!;
      if (attr.name === "value" && isDraftOwner) continue;
      if (!desiredElement.hasAttribute(attr.name)) currentElement.removeAttribute(attr.name);
    }
    const desiredAttrs = desiredElement.attributes;
    for (let i = 0; i < desiredAttrs.length; i += 1) {
      const attr = desiredAttrs[i]!;
      if (attr.name === "value" && isDraftOwner) continue;
      if (currentElement.getAttribute(attr.name) !== attr.value) {
        currentElement.setAttribute(attr.name, attr.value);
      }
    }
    if (tag === "SVG") {
      syncSvgElement(currentElement, desiredElement);
      return;
    }
    if (tag === "INPUT") {
      const currentInput = currentElement as HTMLInputElement;
      const desiredInput = desiredElement as HTMLInputElement;
      if (!isDraftOwner && currentInput.value !== desiredInput.value) {
        currentInput.value = desiredInput.value;
      }
      if (currentInput.checked !== desiredInput.checked) {
        currentInput.checked = desiredInput.checked;
      }
      if (currentInput.disabled !== desiredInput.disabled) {
        currentInput.disabled = desiredInput.disabled;
      }
    } else if (tag === "TEXTAREA") {
      const currentText = currentElement as HTMLTextAreaElement;
      const desiredText = desiredElement as HTMLTextAreaElement;
      if (!isDraftOwner && currentText.value !== desiredText.value) {
        currentText.value = desiredText.value;
      }
      if (currentText.disabled !== desiredText.disabled) {
        currentText.disabled = desiredText.disabled;
      }
    } else if (tag === "SELECT") {
      const currentSelect = currentElement as HTMLSelectElement;
      const desiredSelect = desiredElement as HTMLSelectElement;
      if (currentSelect.disabled !== desiredSelect.disabled) {
        currentSelect.disabled = desiredSelect.disabled;
      }
    } else if (tag === "DETAILS") {
      const currentDetails = currentElement as HTMLDetailsElement;
      const desiredDetails = desiredElement as HTMLDetailsElement;
      if (currentDetails.open !== desiredDetails.open) {
        currentDetails.open = desiredDetails.open;
      }
    }
    const currentChildren = current.childNodes;
    const desiredChildren = desired.childNodes;
    for (let i = 0; i < currentChildren.length; i += 1) {
      morphMatchingDom(currentChildren[i]!, desiredChildren[i]!);
    }
    if (tag === "SELECT") {
      const currentSelect = currentElement as HTMLSelectElement;
      const desiredSelect = desiredElement as HTMLSelectElement;
      if (currentSelect.value !== desiredSelect.value) {
        currentSelect.value = desiredSelect.value;
      }
      if (currentSelect.selectedIndex !== desiredSelect.selectedIndex && desiredSelect.selectedIndex >= 0) {
        currentSelect.selectedIndex = desiredSelect.selectedIndex;
      }
    }
  } finally {
    domMorphDepth -= 1;
  }
}

export function inputKeepsDraft(input: HTMLInputElement | HTMLTextAreaElement): boolean {
  if (input.tagName === "TEXTAREA") return true;
  return !["button", "checkbox", "color", "file", "radio", "range", "reset", "submit"].includes(
    (input as HTMLInputElement).type,
  );
}

export function waitForCameraFrameGap(signal: AbortSignal, ms: number): Promise<void> {
  if (signal.aborted) return Promise.resolve();
  return new Promise((resolve) => {
    const finish = () => {
      window.clearTimeout(timer);
      signal.removeEventListener("abort", finish);
      resolve();
    };
    const timer = window.setTimeout(finish, ms);
    signal.addEventListener("abort", finish);
  });
}
