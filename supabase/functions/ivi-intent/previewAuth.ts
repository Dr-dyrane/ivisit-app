// A short-lived machine credential for the isolated synthetic preview only.
// The browser never receives it. No account or database privileges are granted.
export async function authenticatePreview(req:Request,expectedHash:string,expiresAt:string,now=Date.now()):Promise<string|null>{
  const expires=Date.parse(expiresAt);
  if(!/^[a-f0-9]{64}$/.test(expectedHash)||!Number.isFinite(expires)||expires<=now||expires-now>12*60*60*1000)return null;
  const token=req.headers.get("x-ivi-synthetic-token")||"";
  if(!/^[a-f0-9]{64}$/.test(token))return null;
  const bytes=new Uint8Array(await crypto.subtle.digest("SHA-256",new TextEncoder().encode(token)));
  const actual=Array.from(bytes,x=>x.toString(16).padStart(2,"0")).join("");
  let diff=0;for(let i=0;i<64;i++)diff|=actual.charCodeAt(i)^expectedHash.charCodeAt(i);
  return diff===0?"isolated-synthetic-preview":null;
}
