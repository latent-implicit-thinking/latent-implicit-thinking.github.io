# Implicit Chain-of-Thought

A reading list about reasoning without writing every intermediate step, also discussed as latent reasoning or latent chain-of-thought.

[Visit the reading list](https://latent-implicit-thinking.github.io/).

[中文概览](https://latent-implicit-thinking.github.io/zh/) · [中文阅读路线](https://latent-implicit-thinking.github.io/zh/topics/) · [中文 Markdown 阅读指南](https://latent-implicit-thinking.github.io/data/zh/reading-guide.md)

[Yuntian Deng](https://yuntiandeng.com/) and colleagues first proposed implicit chain-of-thought reasoning in [2023](https://arxiv.org/html/2311.01460v1#S2.SS3): training language models to reason through continuous hidden states rather than write out explicit intermediate steps. The paper's [distillation method](https://arxiv.org/html/2311.01460v1#S3) is one implementation of that proposal. Their [2024 work](https://arxiv.org/abs/2405.14838) introduced step-by-step internalization.

[Horizontal and vertical reasoning](https://latent-implicit-thinking.github.io/topics/#horizontal-and-vertical-reasoning) explains the distinction Deng et al. drew in 2023 between reasoning along a sequence and reasoning through layers, with examples from PonderLM-2, OISD and Loop2Vec. Chen’s vertical CoT and JEPA-Reasoner compare adding positions with adding depth. HIAR maps four stages of a safety rationale to layers. Penelope replaces written steps with repeated passes through decoder layers. Zhou and Lu show how to fit several machine transitions into each generated position.

[MARD](https://latent-implicit-thinking.github.io/papers/yang2026mard/) pairs teacher layers with student layers and matches next-token predictions along the sequence. [LVTR](https://latent-implicit-thinking.github.io/papers/anonymous2026lvtr/) traces how visual clues fade across layers and brings them back at the next sequence position.

- New to the field? [Start with explanations and concrete examples](https://latent-implicit-thinking.github.io/topics/).
- Looking for papers? [Browse the paper list](https://latent-implicit-thinking.github.io/papers/), search by author, title, method, or arXiv ID, and sort by publication date or when papers joined the list. Related background papers are listed separately.
- Using a reference manager or research agent? [Download the list and citations](https://latent-implicit-thinking.github.io/data/) in BibTeX, CSL-JSON, Markdown, or JSON.

The [agent guide](https://latent-implicit-thinking.github.io/llms.txt) explains the available files. The [JSON URL directory](https://latent-implicit-thinking.github.io/data/navigation.json) lists the site's pages, downloads, and topic-specific files with their exact URLs. The introduction's canonical URL is [`/topics/`](https://latent-implicit-thinking.github.io/topics/); [`/start-here/`](https://latent-implicit-thinking.github.io/start-here/) also serves the full introduction.

The original [Latent & Implicit Thinking – Going Beyond CoT Reasoning workshop at ICLR 2026](https://latent-implicit-thinking.github.io/workshop/2026/) is preserved in the workshop archive.

## Papers and coverage

Paper entries live in `_data/papers.yml`; background papers live in `_data/precursors.yml`. The website and downloads under `/data/` are generated from those files. Each topic guide explains the approach, gives an example, and lists its papers oldest first.

The current literature-check date appears on the website and in the JSON metadata. [Recent additions](https://latent-implicit-thinking.github.io/recent/) shows papers added after the initial collection, including older omissions.

New records carry an `added_at` date, distinct from `first_public`. Initial-collection records omit `added_at`. Release history identifies additions by stable paper ID, and the RSS feed includes their titles and source links.

Every paper has a permanent page at `/papers/{id}/`, an individual JSON and Markdown record, and individual citation downloads. The stable ID is an arXiv identifier when available, otherwise a lowercase slug. Earlier full-list anchors remain available. Topic-specific JSON and Markdown files provide smaller downloads with the same summaries and source-linked comparisons.

Method comparisons explain technical differences and connections, with links to the papers. The same notes appear on the papers they discuss and in the JSON and Markdown downloads.

[From System 2 reasoning to System 1 models](https://latent-implicit-thinking.github.io/topics/internalized-reasoning/#method-comparisons) connects the 2023 implicit-CoT proposal, May 2024 stepwise internalization, and Meta's July 2024 output distillation. It also explains the connection to System One decision interfaces such as Jev.

The complete citation downloads describe each entry's linked primary source. Non-arXiv preprints carry separate `preprint` metadata and remain labeled as preprints. Publication records in `_data/publications.yml` provide the published title, ordered authors, year and DOI where available. The published-version downloads contain the available conference and journal records. Release history records additions, metadata updates and removals by ID.

## Contributing

[A paper link and a sentence](https://github.com/latent-implicit-thinking/latent-implicit-thinking.github.io/issues/new?template=quick-paper.yml) are enough to suggest an addition. You can also [report a correction](https://github.com/latent-implicit-thinking/latent-implicit-thinking.github.io/issues/new?template=correction.yml). See [CONTRIBUTING.md](CONTRIBUTING.md) for details.

## Local build

```sh
bundle install
bundle exec jekyll serve
```

## Acknowledgment

Thanks to the [Awesome-Latent-CoT bibliography](https://github.com/EIT-NLP/Awesome-Latent-CoT) and its associated survey, [Reasoning Beyond Language](https://arxiv.org/abs/2505.16782), which helped us find many of these papers.

The site uses [Beautiful Jekyll](https://beautifuljekyll.com/) under its MIT license.

## License

Our categories, summaries, and data are available under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Original papers and third-party works keep their own terms. Site code and the Beautiful Jekyll theme are covered by [LICENSE](LICENSE).
