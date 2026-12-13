// Reads the client's operations from Bank of Georgia's internet bank with the same
// requests its Operations page makes. It runs inside a tab that is already signed
// in at https://ibank.bog.ge; it only reads, and it sends no credentials anywhere.
//
// Every run of moneywiz_import copies this file to private/ibank/fetch.js with the
// first day filled in, so that copy is always ready. Run it in the tab (Chrome
// DevTools MCP: evaluate_script with sourcePath, and filePath
// private/ibank/statements-<today>.json). Run as is, it covers the last 30 days.
async () => {
  const local = (ms) => new Date(ms - new Date(ms).getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  const TO = local(Date.now()); // last day: today
  const FROM = /^\d{4}-\d{2}-\d{2}$/.test("__FROM__") ? "__FROM__" : local(Date.now() - 30 * 86400000); // first day
  const FIELDS = "clientKey,prodGroup,docKey,entryId,essId,operationTitle,nominationOriginal,beneficiary,docNomination,nomination,merchantId,essServiceId,groupImageId,postDate,authDate,operationDate,bonusPoint,status,canCopy,amount,ccy,merchantName,entryGroupNameId,sourceEntryGroup,bonusInfo,cashbackAmount,productName,entryType,printSwift,isInternalOperation,transferBankBic,printFormType,merchantNameInt,counterPartyClient,hasTransferBack,cardLastDigits,accountKey,pfmId,pfmCatId,pfmCatName,pfmParentCatId,pfmParentCatName,bonusType,bonusRate,cashback";
  const headers = { accept: "application/json", "client-language": "EN", "accept-language": "EN" };
  const get = async (url) => {
    const response = await fetch(url, { headers, credentials: "include" });
    if (!response.ok) throw new Error(`${response.status} from ${url.split("?")[0]}: sign in at ibank.bog.ge and run again`);
    return response.json();
  };
  // The upper bound is the start of the day after TO, so TO itself is covered.
  const after = new Date(Date.parse(TO + "T00:00:00Z") + 86400000).toISOString().slice(0, 10);
  // The bank compares in UTC and dates its operations at Tbilisi midnight, which is
  // the evening before in UTC. A lower bound at FROM itself drops the whole first day.
  const before = new Date(Date.parse(FROM + "T00:00:00Z") - 86400000).toISOString().slice(0, 10);
  const page = (cursor) =>
    "https://ibank.bog.ge/rest/transactional/statements?accountKeys=&amountLowerBound=null&amountUpperBound=null&blocked=N&cardIds=" +
    "&includeFields=" + encodeURIComponent(FIELDS) + "&income=N&limit=100&nomination=" +
    "&operationDateTimeLowerBound=" + encodeURIComponent(before + "T00:00:00.000Z") +
    "&operationDateTimeUpperBound=" + encodeURIComponent(after + "T00:00:00.000Z") + "&outcome=N&pfmCatIds=" +
    (cursor ? "&searchAndSort=" + encodeURIComponent(cursor) : "") +
    "&sortFields=operationDate%2CdocKey%26order%3DDESC";

  // This service answers 200 even when the session is over, with no result.
  const info = await get("https://ibank.bog.ge/rest/rb?serviceId=ACCOUNTS_GET_ACCOUNTS_AND_DETAILS");
  if (!info.result) throw new Error(`${info.errorValue || "No account list"}: sign in at ibank.bog.ge and run again`);
  const accounts = info.result.details.flatMap((account) =>
    account.subAccounts.map((sub) => ({ key: String(sub.acctKey), name: account.acctName, currency: sub.ccy })));

  // Each page continues after the "sort" value of the previous page's last row.
  const rows = [];
  let cursor = null;
  for (;;) {
    const data = (await get(page(cursor))).data || [];
    if (data.length === 0) break;
    rows.push(...data);
    const next = data[data.length - 1].sort.join(",");
    if (next === cursor) throw new Error("The bank returned the same page twice");
    if (rows.length > 20000) throw new Error("More than 20000 operations; narrow the dates");
    cursor = next;
    await new Promise((resolve) => setTimeout(resolve, 700));
  }
  // The request starts a day early, and rows can sit a few days outside it.
  const wanted = rows.filter((row) => row.operationDate.slice(0, 10) >= FROM);
  return { type: "bog-ibank-statements", version: 1, fetched_at: new Date().toISOString(), from: FROM, to: TO, accounts, rows: wanted };
}
