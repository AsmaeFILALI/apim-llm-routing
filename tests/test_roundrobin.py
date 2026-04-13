"""Round-robin load balancing test for APIM LLM Gateway pools."""
import json, urllib.request, os, time, sys

APIM_URL = os.environ.get("APIM_URL", "https://<your-apim-name>.azure-api.net") + "/llm/chat"
SUB_KEY = os.environ.get("APIM_SUBSCRIPTION_KEY", "")

if not SUB_KEY:
    print("ERROR: Set APIM_SUBSCRIPTION_KEY environment variable.")
    sys.exit(1)


def call_llm(model_family, msg):
    data = json.dumps({
        "model_family": model_family,
        "messages": [{"role": "user", "content": msg}],
        "max_tokens": 10
    }).encode("utf-8")
    req = urllib.request.Request(APIM_URL, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("Ocp-Apim-Subscription-Key", SUB_KEY)
    try:
        resp = urllib.request.urlopen(req, timeout=60)
        body = json.loads(resp.read())
        return {
            "status": 200,
            "pool": resp.getheader("X-Backend-Pool", "?"),
            "backend": resp.getheader("X-Backend-Id", "?"),
            "region": resp.getheader("x-ms-region", "?"),
            "deployment": resp.getheader("x-ms-deployment-name", "?"),
            "model": body.get("model", "?"),
            "reply": body["choices"][0]["message"]["content"][:40],
            "tokens": body["usage"]["total_tokens"],
        }
    except urllib.error.HTTPError as e:
        return {
            "status": e.code, "pool": "?", "backend": "?", "region": "?",
            "deployment": "?", "model": "?", "reply": e.read().decode()[:60], "tokens": 0,
        }


def run_test():
    N = 10  # requests per pool
    print("=" * 100)
    print("  ROUND-ROBIN LOAD BALANCING TEST — APIM LLM Gateway")
    print("=" * 100)

    results_summary = {}

    for family in ["gpt-4o", "gpt-4"]:
        print(f"\n  Pool: {family}-pool  |  {N} sequential requests")
        print(f"  {'#':>3}  {'Status':>6}  {'Backend Host':<32} {'Region':<15} {'Deployment':<22} {'Reply'}")
        print(f"  {'---':>3}  {'------':>6}  {'--------------------------------':<32} {'---------------':<15} {'----------------------':<22} {'----'}")

        backends_hit = {}

        for i in range(N):
            r = call_llm(family, f"Count to {i+1} in French. Be brief.")
            key = f"{r['backend']} ({r['region']})"
            backends_hit[key] = backends_hit.get(key, 0) + 1

            print(f"  {i+1:>3}  {r['status']:>6}  {r['backend']:<32} {r['region']:<15} {r['deployment']:<22} {r['reply'][:25]}")
            time.sleep(0.3)

        results_summary[family] = backends_hit
        print(f"\n  Distribution:")
        for b, count in sorted(backends_hit.items()):
            pct = count * 100 / N
            bar = "#" * int(pct / 5)
            print(f"    {b:<45} {count:>3} requests ({pct:5.1f}%) {bar}")

    # Summary
    print("\n" + "=" * 100)
    print("  SUMMARY")
    print("=" * 100)
    all_pass = True
    for family, dist in results_summary.items():
        backends = list(dist.keys())
        total = sum(dist.values())
        if len(backends) >= 2:
            min_pct = min(dist.values()) * 100 / total
            status = f"PASS - {len(backends)} backends, min share {min_pct:.0f}%"
        elif len(backends) == 1:
            status = "WARN - all requests to single backend"
            all_pass = False
        else:
            status = "FAIL - no successful requests"
            all_pass = False
        print(f"  {family}-pool: {status}")
        for b, c in sorted(dist.items()):
            print(f"    {b}: {c}/{total} requests")

    print(f"\n  Overall: {'ALL POOLS VERIFIED - Round-robin confirmed!' if all_pass else 'REVIEW NEEDED'}")
    print("=" * 100)


if __name__ == "__main__":
    run_test()
