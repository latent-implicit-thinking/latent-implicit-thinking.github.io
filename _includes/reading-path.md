## Horizontal and vertical reasoning

{% assign axes = site.data.comparisons.internalized | where: "title", "Horizontal and vertical reasoning" | first %}{{ axes.text }}

{% for url in axes.source_urls %}[{{ axes.source_labels[forloop.index0] }}]({{ url }}){% unless forloop.last %} · {% endunless %}{% endfor %}

[PonderLM-2]({{ '/papers/2509.23184/' | absolute_url }}) compares adding a new position with updating the current one in [Table 9](https://arxiv.org/html/2509.23184v4#A8.T9).

{% assign positions = site.data.comparisons.recurrent | where: "title", "Where does the next reasoning step go?" | first %}{{ positions | lit_comparison_markdown }}

{% assign layers = site.data.comparisons.internalized | where: "title", "Moving written steps into layers" | first %}{{ layers | lit_comparison_markdown }}

{% assign mard = site.data.comparisons.internalized | where: "title", "What does each layer learn from the teacher?" | first %}{{ mard | lit_comparison_markdown }}

{% assign lvtr = site.data.comparisons.continuous | where: "title", "How does LVTR recover a visual clue?" | first %}{{ lvtr | lit_comparison_markdown }}

## A short reading path

Five papers, in date order: the implicit-CoT proposal, stepwise internalization, recurrent continuous states, self-distillation, and a survey of the wider field. [Read the guide]({{ '/topics/#reading-path' | absolute_url }}) or [browse all papers]({{ '/papers/' | absolute_url }}).

The 2023 paper describes compiling deliberate System 2 reasoning into System 1 responses. Stepwise Internalization trains that direct-answer behavior by gradually removing written steps. [Compare these methods with Meta's System 2 distillation and read about System One decision models]({{ '/topics/internalized-reasoning/#method-comparisons' | absolute_url }}).
{% for paper_id in site.data.reading_path %}{% assign paper = paper_id | lit_paper_by_id %}{% assign record = paper | lit_record %}
### {{ paper.first_public }} — [{{ paper.title }}]({{ record.record_url }})

Authors: {{ paper.authors | lit_authors_markdown }}.

{{ paper.summary }}

[Original paper]({{ paper.paper_url }}) · [JSON record]({{ record.json_url }}) · [BibTeX]({{ record.bibtex_url }}) · [CSL-JSON]({{ record.csl_url }})
{% endfor %}
