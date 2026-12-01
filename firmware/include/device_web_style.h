#pragma once

// All three configuration pages use the same flash-resident stylesheet.
const char DEVICE_WEB_STYLE[] PROGMEM = R"CSS(
:root{color-scheme:light dark;--bg:#f1f3f6;--card:#fff;--ink:#20242a;--muted:#505963;--line:#d4d9df;
  --action:#174fa5;--button:#fff;--danger:#aa2834;--accent:#edbd41}
@media(prefers-color-scheme:dark){:root{--bg:#15181c;--card:#20252a;--ink:#f2f4f6;--muted:#bdc6cf;
  --line:#47515a;--action:#98c3ff;--button:#11263d;--danger:#ffabb2}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.45 system-ui,-apple-system,sans-serif}
main{width:min(100%,800px);margin:auto;padding:clamp(16px,4vw,34px)}
header{display:flex;align-items:center;gap:12px;margin:0 0 18px}
header:before{content:"";width:5px;height:26px;border-radius:2px;background:var(--accent)}
h1,h2,p,dl,dd{margin:0}h1{font-size:24px;letter-spacing:-.03em}h2{font-size:17px}
header small{margin-left:auto;white-space:nowrap}small,p,dt{font-size:14px;color:var(--muted)}
.layout{display:grid;gap:14px;align-items:start}.column{display:grid;gap:14px;min-width:0}
@media(min-width:660px){.layout{grid-template-columns:1fr 1.1fr}}
section{min-width:0;padding:18px;background:var(--card);border:1px solid var(--line);border-radius:12px}
section>*+*,form>*+*{margin-top:12px}section>p{margin-top:5px}
.times{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
label{display:block;min-width:0;font-size:14px;font-weight:600}
input:not([type=checkbox]):not([type=range]){display:block;width:100%;min-width:0;height:40px;margin-top:5px;padding:5px 9px;
  border:1px solid var(--line);border-radius:6px;color:var(--ink);background:var(--bg);font:inherit;font-size:16px}
input[type=range]{width:100%;margin:0;accent-color:var(--action);height:30px}
input[type=checkbox]{margin-right:6px;accent-color:var(--action)}
input:focus-visible,button:focus-visible,a:focus-visible{outline:3px solid var(--action);outline-offset:2px}
button{min-height:38px;padding:7px 14px;border:1px solid transparent;border-radius:7px;background:var(--action);
  color:var(--button);font:600 14px system-ui;cursor:pointer}
button.danger{color:var(--danger);background:transparent;border-color:var(--line)}
a{color:var(--action);text-underline-offset:3px}.line,dl div{display:flex;align-items:center;justify-content:space-between;gap:8px}
output,dd,small{font-variant-numeric:tabular-nums}output{font-weight:650}
dl div+div{border-top:1px solid var(--line)}dl div{padding:5px 0}dd{text-align:right;overflow-wrap:anywhere}
.actions{display:flex;align-items:center;flex-wrap:wrap;gap:12px}.actions form{margin:0}
[role=status]:empty{display:none}[role=status]{color:var(--muted);font-size:14px;white-space:pre-wrap}
.single{max-width:510px}.details{margin-top:14px}h2 label{font:inherit}
)CSS";
