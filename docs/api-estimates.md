# API-equivalent estimates

MUTX estimates what the recorded tokens would cost at standard, short-context API rates in US dollars. **Your actual subscription, credits, quota and invoice can differ.** The calculation runs offline. It uses one rate sheet across the selected period, including older sessions.

## How to read an estimate

Multiply each token count by its rate per million, add the results and divide by 1,000,000. Fresh input excludes cached reads and cache writes. Count each output token once, including any reasoning already in the output total.

For example, 2,000 fresh input tokens, 9,000 cached reads and 100 output tokens on [GPT-5.3-Codex](https://developers.openai.com/api/docs/models/gpt-5.3-codex) give an estimate of $0.006475.

MUTX matches the provider and model ID exactly. An unknown ID or a missing rate for a recorded category leaves the estimate unavailable. A local override replaces the entire price row for that provider and model. Use finite, nonnegative USD rates per million tokens. Set each applicable cache-write rate separately. A zero rate explicitly makes that category free.

## Sources and limits

Rates checked **December 12, 2026** in [OpenAI API pricing](https://developers.openai.com/api/docs/pricing.md) and [Anthropic API pricing](https://platform.claude.com/docs/en/about-claude/pricing). See [Claude model IDs and retirement dates](https://platform.claude.com/docs/en/about-claude/model-deprecations) and the [Haiku 4.5 alias](https://platform.claude.com/docs/en/models/haiku-4-5/overview). Older Codex rates come from OpenAI's model pages for [5](https://developers.openai.com/api/docs/models/gpt-5-codex), [5.1](https://developers.openai.com/api/docs/models/gpt-5.1-codex), [5.1 Mini](https://developers.openai.com/api/docs/models/gpt-5.1-codex-mini), [5.1 Max](https://developers.openai.com/api/docs/models/gpt-5.1-codex-max) and [5.2](https://developers.openai.com/api/docs/models/gpt-5.2-codex).

The comparison excludes long-context premiums, service tiers, regional charges, discounts, tools, hosted compute and taxes. Haiku 5.5 uses the rate for prompts up to 100,000 tokens. Claude cache writes use the five-minute and one-hour prices. OpenAI's separate 30-minute and 12-hour cache-write charges are outside this calculation.
