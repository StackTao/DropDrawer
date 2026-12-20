// Real browser WebAuthn ceremonies with a disposable virtual authenticator.
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { chromium, webkit } from "playwright";

const origin = process.argv[2];
assert.match(origin, /^http:\/\/localhost:\d+$/);
const password = "test-passkey-password";
function code(offset) {
  const step = Buffer.alloc(8);
  step.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000) + offset));
  const mac = createHmac("sha1", "test-only-totp").update(step).digest();
  return String((mac.readUInt32BE(mac[19] & 15) & 0x7fffffff) % 1000000).padStart(6, "0");
}
const browser = await chromium.launch();
try {
  const context = await browser.newContext({ locale: "zh-CN" });
  const page = await context.newPage();
  page.setDefaultTimeout(8000);
  const cdp = await context.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
    protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true,
    isUserVerified: true, automaticPresenceSimulation: true,
  } });
  const post = (path, data, source = origin) => context.request.post(origin + "/api/admin/" + path,
    { data, headers: { Origin: source } });
  const session = async () => (await context.request.get(origin + "/api/admin/session")).json();
  assert.equal((await post("passkeys/start", {}, "https://other.example")).status(), 400);
  assert.equal((await post("login", { username: "passkey-test", password })).status(), 401);
  const signIn = () => post("login", { username: "passkey-test", password, totp_code: code(-1) });
  // The previous time step can expire while the password hash is checked.
  const first = await signIn();
  assert.equal(first.ok() || (await signIn()).ok(), true);
  assert.equal((await post("me/passkeys/start", { label: "test", password, code: "" })).status(), 400);

  // Even a forged UI flag must not authorize registration on the server.
  const dialog = page.getByRole("dialog");
  await page.route("**/api/admin/session", async route => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), recovery_verified: true } });
  });
  await page.goto(origin + "/admin");
  await page.getByText("身份已验证", { exact: true }).waitFor();
  assert.equal(await page.locator("#me-cur").count(), 0);
  await page.getByRole("button", { name: "添加", exact: true }).click();
  await dialog.getByLabel("密钥名称").fill("Unverified");
  assert.equal(await dialog.getByLabel("当前密码").count(), 0);
  assert.equal(await dialog.getByLabel("当前验证码").count(), 0);
  await page.unroute("**/api/admin/session");
  const denied = page.waitForResponse(r => r.url().endsWith("/me/passkeys/start"));
  await dialog.getByRole("button", { name: "添加通行密钥" }).click();
  assert.equal((await denied).status(), 400);
  await page.locator("#me-cur").waitFor();
  // Opening the dialog must focus its first field before the user can tab away.
  const focused = await page.getByRole("button", { name: "添加", exact: true }).evaluate(button => {
    button.click();
    return document.activeElement === document.querySelector('[role="dialog"] input');
  });
  assert.equal(focused, true, "registration dialog must focus the name field immediately");
  await dialog.getByLabel("密钥名称").fill("Test device");
  await dialog.getByLabel("当前密码").fill(password);
  await dialog.getByLabel("当前验证码").fill(code(0));
  // A rejected start never issues a finish request. Report the failed step
  // immediately and install both listeners before submitting the dialog.
  await Promise.all([
    ...["start", "finish"].map(async step => {
      const response = await page.waitForResponse(origin + "/api/admin/me/passkeys/" + step);
      assert.equal(response.status(), 200, "passkey registration " + step);
    }),
    dialog.getByRole("button", { name: "添加通行密钥" }).click(),
  ]);
  await page.getByText("Test device", { exact: true }).waitFor();
  assert.equal((await session()).passkeys.length, 1);
  await post("logout", {});
  await page.goto(origin + "/admin");
  const login = async () => {
    const response = page.waitForResponse(r => r.url().endsWith("/passkeys/login"));
    await page.locator("#loginPasskey").click();
    return response;
  };
  await page.route("**/passkeys/login", route => {
    const body = route.request().postDataJSON();
    body.credential.response.signature = "AAAA";
    return route.continue({ postData: JSON.stringify(body) });
  }, { times: 1 });
  assert.equal((await login()).status(), 401);
  assert.equal((await context.request.get(origin + "/api/admin/session")).status(), 401);
  // A client cannot lower the server's required user verification policy.
  await page.route("**/passkeys/start", async route => {
    const result = await route.fetch();
    const json = await result.json();
    assert.equal(json.publicKey.userVerification, "required");
    json.publicKey.userVerification = "discouraged";
    await route.fulfill({ response: result, json });
  }, { times: 1 });
  await cdp.send("WebAuthn.setResponseOverrideBits", { authenticatorId, isBadUV: true });
  assert.equal((await login()).status(), 401);
  await cdp.send("WebAuthn.setResponseOverrideBits", { authenticatorId });
  const signed = await login();
  assert.equal(signed.status(), 200);
  const account = await session();
  assert.equal(account.role, "viewer");
  assert.equal(account.totp_enabled, true);
  assert.ok(account.passkeys[0].last_used_at);
  assert.equal((await post("passkeys/login", signed.request().postDataJSON())).status(), 400);
  await page.locator("#appView").waitFor();
  const oldCookie = (await context.cookies()).find(c => c.name === "dd_admin_session");
  await page.goto(origin + "/admin#/me");
  await page.getByRole("button", { name: "移除", exact: true }).click();
  await dialog.getByLabel("当前密码").fill(password);
  await dialog.getByLabel("当前验证码").fill(code(1));
  const removed = page.waitForResponse(r => r.url().endsWith("/passkeys/remove"));
  await dialog.getByRole("button", { name: "移除通行密钥" }).click();
  assert.equal((await removed).status(), 200);
  assert.deepEqual((await session()).passkeys, []);
  assert.equal((await context.request.get(origin + "/api/admin/session", {
    headers: { Authorization: "Bearer " + oldCookie.value },
  })).status(), 401);
  await post("logout", {});
  await page.goto(origin + "/admin");
  assert.equal((await login()).status(), 401);
  assert.equal((await context.request.get(origin + "/api/admin/session")).status(), 401);
} finally {
  await browser.close();
}


// WebKit does not expose Chromium's virtual authenticator. Exercise the
// real same-origin request, English login UI and required verification policy.
const safari = await webkit.launch();
try {
  const page = await safari.newPage({ locale: "en-US", viewport: { width: 375, height: 740 } });
  await page.goto(origin + "/admin");
  await page.locator("#loginSubmit").waitFor({ timeout: 8000 });
  await page.getByRole("button", { name: "Forgot password?" }).click();
  await page.getByText("Set or reset your password", { exact: true }).waitFor();
  assert.equal(await page.locator("#loginSubmit").isHidden(), true);
  assert.equal(await page.locator("#loginGoogle").isHidden(), true);
  assert.match(await page.locator("#recoveryHelp").innerText(), /admin-account/);
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
  await page.locator("#loginBack").click();
  await page.locator("#loginPassword").waitFor();
  const supported = await page.evaluate(() => !!window.PublicKeyCredential && !!navigator.credentials);
  const button = page.getByRole("button", { name: "Sign in with a passkey" });
  if (supported) await button.waitFor({ timeout: 8000 });
  else assert.equal(await page.locator("#loginPasskey").isHidden(), true);
  const options = await page.evaluate(async () => {
    const res = await fetch("/api/admin/passkeys/start", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: "{}",
    });
    return (await res.json()).publicKey;
  });
  assert.equal(options.userVerification, "required");
  assert.equal(options.rpId, "localhost");
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
} finally {
  await safari.close();
}
