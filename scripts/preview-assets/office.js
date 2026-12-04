import { Ream } from "reamkit";
self.onmessage = async ({data}) => {
  try {
    const doc = Ream.parse(new Uint8Array(data));
    const html = await doc.convert("html");
    self.postMessage(new TextDecoder().decode(html));
  } catch { self.postMessage(null); }
};
