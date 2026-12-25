# frozen_string_literal: true

require "json"
require "cgi"

module Literature
  module_function

  def last_additions_at(releases)
    Array(releases).select { |release| !Array(release["added_papers"]).empty? }.map { |release| release.fetch("date").to_s }.max
  end

  def absolute(site, path)
    site.config.fetch("url").sub(%r{/$}, "") + site.config["baseurl"].to_s.sub(%r{/$}, "") + path
  end

  def author_names(value)
    value.is_a?(Array) ? value : value.to_s.split(", ")
  end

  def author_profile(site, name)
    profile = site.data.fetch("authors", {})[name]
    {"name" => name}.merge(profile) if profile
  end

  def author_profiles(site, paper)
    author_names(paper.fetch("authors")).each_with_object([]) do |name, profiles|
      next if Array(paper["organization_authors"]).include?(name)
      profile = author_profile(site, name)
      profiles << profile if profile
    end
  end

  def author_html(site, name)
    label = CGI.escapeHTML(name.to_s)
    profile = author_profile(site, name)
    profile ? %(<a href="#{CGI.escapeHTML(profile.fetch('url'))}">#{label}</a>) : label
  end

  def authors_html(site, names)
    author_names(names).map { |name| author_html(site, name) }.join(", ")
  end

  def authors_markdown(site, names)
    author_names(names).map do |name|
      label = name.gsub(/[\\\[\]]/) { |char| "\\#{char}" }
      profile = author_profile(site, name)
      profile ? "[#{label}](#{profile.fetch('url')})" : label
    end.join(", ")
  end

  def scholarly_authors(site, paper)
    author_names(paper.fetch("authors")).map do |name|
      organization = Array(paper["organization_authors"]).include?(name)
      author = {"@type" => organization ? "Organization" : "Person", "name" => name}
      profile = organization ? nil : author_profile(site, name)
      if profile
        author["url"] = profile.fetch("url")
        author["sameAs"] = profile["same_as"] if profile["same_as"]
      end
      author
    end
  end

  def record(site, paper)
    precursor = site.data.fetch("precursors").any? { |item| item["id"] == paper["id"] }
    path = "/papers/#{paper.fetch('id')}/"
    prefix = precursor ? "precursor-" : "paper-"
    result = paper.merge(
      "author_names" => paper.fetch("authors").split(", "),
      "record_url" => absolute(site, path),
      "legacy_record_url" => absolute(site, "/papers/##{prefix}#{paper['id'].tr('.', '-')}"),
      "citation_date" => paper.fetch("citation_date", paper.fetch("first_public")),
      "json_url" => absolute(site, path + "record.json"),
      "markdown_url" => absolute(site, path + "index.md"),
      "bibtex_url" => absolute(site, path + "citation.bib"),
      "csl_url" => absolute(site, path + "citation.csl.json")
    )
    profiles = author_profiles(site, paper)
    result["author_profiles"] = profiles unless profiles.empty?
    result["pdf_url"] = "https://arxiv.org/pdf/#{arxiv_id(paper)}" if arxiv_id(paper)
    publication = site.data.fetch("publications", {})[paper["id"]]
    if publication
      result.merge!("publication" => publication,
                    "publication_bibtex_url" => absolute(site, path + "publication.bib"),
                    "publication_csl_url" => absolute(site, path + "publication.csl.json"))
    end
    demos = demos_for_paper(site, paper)
    result["demos"] = demos unless demos.empty?
    comparisons = comparisons_for_paper(site, paper)
    result["method_comparisons"] = comparisons unless comparisons.empty?
    explanations = site.data.fetch("explanations", []).select { |item| item.fetch("paper_ids").include?(paper.fetch("id")) }
    result["explanations_and_discussion"] = explanations unless explanations.empty?
    result
  end

  def explanation_markdown(resource, language = "en")
    wording = language == "zh" ? resource.fetch("zh") : resource
    "- [#{wording.fetch('title')}](#{resource.fetch('url')}) — #{wording.fetch('source_label')} · #{resource.fetch('publisher')} · #{resource.fetch('date')}. #{wording.fetch('description')}"
  end

  def comparisons_for_paper(site, paper)
    site.data.fetch("comparisons", {}).flat_map do |topic_id, comparisons|
      method = site.data.fetch("methods").find { |item| item.fetch("id") == topic_id }
      comparisons.select { |item| item.fetch("source_ids").include?(paper.fetch("id")) }.map do |comparison|
        comparison.merge("topic_id" => topic_id, "topic_label" => method.fetch("label"),
                         "topic_url" => absolute(site, method.fetch("url")))
      end
    end
  end

  def comparison_markdown(site, comparison)
    lines = ["**#{comparison.fetch('title')}**", comparison.fetch("text")]
    lines << "Sources: " + comparison.fetch("source_urls").each_with_index.map do |url, index|
      "[#{comparison.fetch('source_labels')[index]}](#{url})"
    end.join(" · ")
    records = site.data.fetch("papers") + site.data.fetch("precursors")
    lines << "Paper details: " + comparison.fetch("source_ids").map do |id|
      paper = records.find { |item| item.fetch("id") == id }
      "[#{paper.fetch('title')}](#{absolute(site, '/papers/' + id + '/')})"
    end.join(" · ")
    lines.join("\n\n")
  end

  def demos_for_paper(site, paper)
    site.data.fetch("demos", []).each_with_object([]) do |demo, result|
      link = demo.fetch("paper_relationships").find { |item| item.fetch("paper_id") == paper.fetch("id") }
      result << demo.merge("relationship" => link.fetch("relationship")) if link
    end
  end

  def demo_markdown(site, demo)
    label = demo["relationship"] == "related_method" ? "Related-method demo" : "Demo"
    lines = ["#{label}: [#{demo.fetch('title')}](#{demo.fetch('url')})", demo.fetch("description"),
             demo["limitations"], "[Model details](#{demo.fetch('model_url')})"].compact
    demo.fetch("paper_relationships").each do |link|
      paper = (site.data.fetch("papers") + site.data.fetch("precursors")).find { |item| item.fetch("id") == link.fetch("paper_id") }
      relationship = link.fetch("relationship") == "implementation" ? "Implements" : "Related method"
      lines << "#{relationship}: [#{paper.fetch('title')}](#{absolute(site, '/papers/' + paper.fetch('id') + '/')})."
    end
    lines.join("\n\n")
  end

  def key(site, paper)
    prefix = site.data.fetch("precursors").any? { |item| item["id"] == paper["id"] } ? "lit_precursor_" : "lit_"
    prefix + paper.fetch("id").tr(".", "_")
  end

  def arxiv_id(paper)
    return paper["arxiv"] if paper["arxiv"]
    # Older background records store the identifier only in their source URL.
    paper["id"] if paper["id"].to_s.match?(/\A\d{4}\.\d{4,5}\z/) && paper["paper_url"] == "https://arxiv.org/abs/#{paper['id']}"
  end

  def url_based_publication?(paper, publication)
    return false if publication.key?("doi") || paper.key?("doi")
    return true if publication["type"] == "paper-conference"

    publication["type"] == "article-journal" && publication["source_url"] == publication["url"] &&
      %w[issue pages].all? { |field| !publication[field].to_s.strip.empty? }
  end

  def canonical_publication(site, paper)
    return nil if preprint?(paper) || web_publication?(paper)

    publication = site.data.fetch("publications", {})[paper.fetch("id")]
    raise "#{paper['id']}: missing verified publication" unless publication && publication["url"] == paper.fetch("paper_url")

    if url_based_publication?(paper, publication)
      raise "#{paper['id']}: missing publication URL" unless publication["url"].to_s.start_with?("https://")
    elsif !publication["doi"].to_s.match?(%r{\A10\.\d{4,9}/\S+\z}) || publication["doi"] != paper["doi"]
      raise "#{paper['id']}: missing or mismatched publication DOI"
    end

    publication
  end

  def preprint?(paper)
    !!(arxiv_id(paper) || paper["preprint"])
  end

  def web_publication?(paper)
    paper["source_type"] == "web-publication"
  end

  def openreview_submission?(paper)
    web_publication?(paper) && paper["paper_url"].to_s.start_with?("https://openreview.net/pdf?id=") &&
      ["ACL ARR 2026 January Submission", "ICLR 2027 Conference Submission"].include?(paper["venue"])
  end

  def csl(site, paper, publication = nil)
    canonical = publication.nil?
    publication ||= canonical_publication(site, paper)
    entry = record(site, paper)
    custom = {"record_url" => entry["record_url"], "first_public" => paper["first_public"],
              "collection" => key(site, paper).start_with?("lit_precursor_") ? "precursor" : "core"}
    if publication
      value = {"id" => key(site, paper) + (canonical ? "" : "_published"), "type" => publication.fetch("type"),
               "title" => publication.fetch("title"), "author" => publication.fetch("author_names").map { |name| {"literal" => name} },
               "issued" => {"date-parts" => [[publication.fetch("year")]]},
               "container-title" => publication.fetch("container_title"), "URL" => publication.fetch("url"),
               "custom" => custom.merge("citation_basis" => arxiv_id(paper) ? "Verified published version; distinct from the arXiv preprint." : (paper["preprint"] ? "Verified published version; distinct from the preprint." : "Verified published version."),
                                         "source_url" => publication.fetch("source_url"), "verified_at" => publication.fetch("verified_at"))}
      {"DOI" => "doi", "page" => "pages", "volume" => "volume", "publisher" => "publisher"}.each do |target, source|
        value[target] = publication[source] if publication[source]
      end
      if publication["type"] == "thesis"
        value["publisher"] = value.delete("container-title")
        value["genre"] = "PhD thesis"
      end
      value["issue"] = publication["issue"] if publication["issue"]
      value["page"] = publication["article_number"] if publication["article_number"] && !publication["pages"]
      value
    elsif web_publication?(paper)
      {"id" => key(site, paper), "type" => "webpage", "title" => paper.fetch("title"),
       "author" => entry.fetch("author_names").map { |name| {"literal" => name} },
       "issued" => {"date-parts" => [entry.fetch("citation_date").split("-").map(&:to_i)]},
       "container-title" => paper.fetch("venue"), "URL" => paper.fetch("paper_url"),
       "custom" => custom}
    elsif paper["preprint"]
      preprint = paper.fetch("preprint")
      value = {"id" => key(site, paper), "type" => "article", "title" => paper.fetch("title"),
               "author" => entry.fetch("author_names").map { |name| {"literal" => name} },
               "issued" => {"date-parts" => [entry.fetch("citation_date").split("-").map(&:to_i)]},
               "genre" => "Preprint", "archive" => preprint.fetch("repository"),
               "DOI" => paper.fetch("doi"), "URL" => paper.fetch("paper_url"),
               "custom" => custom.merge("citation_basis" => "Verified DOI preprint; not a conference or journal publication.",
                                         "source_url" => preprint.fetch("source_url"), "verified_at" => preprint.fetch("verified_at"))}
      value["version"] = preprint["version"] if preprint["version"]
      value
    else
      {"id" => key(site, paper), "type" => "article", "title" => paper.fetch("title"),
       "author" => entry.fetch("author_names").map { |name| {"literal" => name} },
       "issued" => {"date-parts" => [entry.fetch("citation_date").split("-").map(&:to_i)]},
       "genre" => "Preprint", "archive" => "arXiv", "number" => "arXiv:#{paper['id']}", "URL" => paper.fetch("paper_url"),
       "custom" => custom.merge("citation_basis" => "ArXiv preprint, using its initial submission date; source URL is not version-pinned.")}
    end
  end

  def tex(value)
    value.to_s.gsub(/[&%_#$]/) { |char| "\\#{char}" }
  end

  def bib_authors(names, paper)
    organizations = Array(paper["organization_authors"])
    names.map { |name| organizations.include?(name) ? "{#{tex(name)}}" : tex(name) }.join(" and ")
  end

  def bib(site, paper, publication = nil)
    canonical = publication.nil?
    publication ||= canonical_publication(site, paper)
    if publication
      kind = {"paper-conference" => "inproceedings", "article-journal" => "article", "chapter" => "incollection", "thesis" => "phdthesis"}.fetch(publication.fetch("type"))
      container = {"article" => "journal", "phdthesis" => "school"}.fetch(kind, "booktitle")
      fields = {"title" => " {#{tex(publication.fetch('title'))}} ", "author" => bib_authors(publication.fetch("author_names"), paper),
                "year" => publication.fetch("year"), container => tex(publication.fetch("container_title"))}
      %w[publisher volume pages].each { |field| fields[field] = tex(publication[field]) if publication[field] }
      fields["doi"] = publication["doi"] if publication["doi"]
      fields.delete("publisher") if kind == "phdthesis"
      fields["number"] = tex(publication["issue"]) if publication["issue"]
      fields["pages"] = tex(publication["article_number"]) if publication["article_number"] && !publication["pages"]
      fields["url"] = publication.fetch("url")
      citation_key = key(site, paper) + (canonical ? "" : "_published")
    elsif web_publication?(paper)
      kind = "misc"
      fields = {"title" => " {#{tex(paper.fetch('title'))}} ", "author" => bib_authors(paper.fetch("authors").split(", "), paper),
                "year" => paper.fetch("citation_date", paper.fetch("first_public"))[0, 4],
                "howpublished" => tex(paper.fetch("venue")), "url" => paper.fetch("paper_url")}
      citation_key = key(site, paper)
    elsif paper["preprint"]
      preprint = paper.fetch("preprint")
      note = "#{preprint.fetch('repository')} preprint"
      note += ", version #{preprint['version']}" if preprint["version"]
      kind = "misc"
      fields = {"title" => " {#{tex(paper.fetch('title'))}} ", "author" => bib_authors(paper.fetch("authors").split(", "), paper),
                "year" => paper.fetch("citation_date", paper.fetch("first_public"))[0, 4],
                "note" => tex(note), "doi" => tex(paper.fetch("doi")), "url" => paper.fetch("paper_url")}
      citation_key = key(site, paper)
    else
      kind = "misc"
      fields = {"title" => " {#{tex(paper.fetch('title'))}} ", "author" => bib_authors(paper.fetch("authors").split(", "), paper),
                "year" => paper.fetch("citation_date", paper.fetch("first_public"))[0, 4], "note" => "arXiv preprint",
                "eprint" => paper.fetch("id"), "archivePrefix" => "arXiv", "url" => paper.fetch("paper_url")}
      citation_key = key(site, paper)
    end
    "@#{kind}{#{citation_key},\n" + fields.map { |name, value| "  #{name} = {#{value}}" }.join(",\n") + "\n}\n"
  end

  def markdown(site, paper)
    entry = record(site, paper)
    preprint = preprint?(paper)
    web_source = if openreview_submission?(paper)
                   "#{paper.fetch('venue')}. Posted on OpenReview: #{entry.fetch('citation_date')}."
                 elsif web_publication?(paper)
                   "Published in #{paper.fetch('venue')}: #{entry.fetch('citation_date')}."
                 end
    source_links = ["[Original paper](#{paper.fetch('paper_url')})"]
    source_links << "[PDF](#{entry.fetch('pdf_url')})" if entry["pdf_url"]
    source_links << "[HTML](#{entry.fetch('html_url')})" if entry["html_url"]
    source_links << "[Reading-list entry](#{entry.fetch('record_url')})"
    lines = ["# #{paper.fetch('title')}", "", "Authors: #{authors_markdown(site, paper.fetch('authors'))}.", "",
             paper["summary"] || paper.fetch("connection"), "", "First public: #{paper.fetch('first_public')}.",
             *Array(web_source),
             *(arxiv_id(paper) ? ["ArXiv initial submission: #{entry.fetch('citation_date')}."] : []),
             *(paper["preprint"] ? ["#{paper['preprint'].fetch('repository')} preprint#{paper['preprint']['version'] ? ', version ' + paper['preprint']['version'] : ''}: #{entry.fetch('citation_date')}.", "DOI: #{paper.fetch('doi')}."] : []), "",
             source_links.join(" · "),
             "[#{preprint ? 'Preprint ' : ''}BibTeX](#{entry.fetch('bibtex_url')}) · [#{preprint ? 'Preprint ' : ''}CSL-JSON](#{entry.fetch('csl_url')}) · [JSON record](#{entry.fetch('json_url')})"]
    lines << "[Code](#{paper['code_url']})" if paper["code_url"]
    lines += ["", "Related terms: #{paper['related_terms'].join(', ')}."] if paper["related_terms"]
    unless entry.fetch("method_comparisons", []).empty?
      lines += ["", "## Method comparisons", ""]
      entry.fetch("method_comparisons").each { |comparison| lines += [comparison_markdown(site, comparison), ""] }
    end
    unless entry.fetch("demos", []).empty?
      lines += ["", "## Demos", ""]
      entry.fetch("demos").each { |demo| lines += [demo_markdown(site, demo), ""] }
    end
    unless entry.fetch("explanations_and_discussion", []).empty?
      lines += ["", "## Explanations and discussion", ""]
      entry.fetch("explanations_and_discussion").each { |resource| lines << explanation_markdown(resource) }
    end
    lines << "\nDate note: #{paper['first_public_note']} [Source](#{paper['first_public_source']})." if paper["first_public_note"]
    if entry["publication"]
      pub = entry["publication"]
      lines += ["", "## Published version", "", "#{pub['title']}. #{pub['author_names'].join(', ')}. #{pub['container_title']}, #{pub['year']}.",
                "[Publication](#{pub['url']}) · [BibTeX](#{entry['publication_bibtex_url']}) · [CSL-JSON](#{entry['publication_csl_url']})",
                "[Publication record](#{pub['source_url']})."]
    end
    methods = site.data.fetch("methods").select { |method| Array(paper["lens"]).include?(method["id"]) }
    unless methods.empty?
      lines += ["", "## Approaches", ""] + methods.map { |method| "- [#{method['label']}](#{absolute(site, method['url'])}): #{method['definition']}" }
    end
    additions_date = last_additions_at(site.data.fetch("releases", []))
    additions_text = additions_date ? "; last additions #{additions_date}" : ""
    lines += ["", "Reading-list version #{site.data.fetch('meta').fetch('version')}#{additions_text}; literature checked through #{site.data.fetch('meta').fetch('search_refreshed_at')}.\n"]
    lines.join("\n")
  end

  module Filters
    def lit_author_html(name)
      Literature.author_html(@context.registers[:site], name)
    end

    def lit_authors_html(names)
      Literature.authors_html(@context.registers[:site], names)
    end

    def lit_authors_markdown(names)
      Literature.authors_markdown(@context.registers[:site], names)
    end

    def lit_scholarly_authors(paper)
      Literature.scholarly_authors(@context.registers[:site], paper)
    end

    def lit_last_additions_at(releases)
      Literature.last_additions_at(releases)
    end

    def lit_openreview_submission(paper)
      Literature.openreview_submission?(paper)
    end

    def lit_arxiv_id(paper)
      Literature.arxiv_id(paper)
    end

    def lit_paper_by_id(id)
      site = @context.registers[:site]
      (site.data.fetch("papers") + site.data.fetch("precursors")).find { |paper| paper.fetch("id") == id }
    end

    def lit_record(paper)
      Literature.record(@context.registers[:site], paper)
    end

    def lit_csl(paper)
      Literature.csl(@context.registers[:site], paper)
    end

    def lit_bib(paper)
      Literature.bib(@context.registers[:site], paper)
    end

    def lit_demo_markdown(demo)
      Literature.demo_markdown(@context.registers[:site], demo)
    end

    def lit_comparison_markdown(comparison)
      Literature.comparison_markdown(@context.registers[:site], comparison)
    end

    def lit_explanation_markdown(resource, language = "en")
      Literature.explanation_markdown(resource, language)
    end
  end

  class GeneratedPage < Jekyll::PageWithoutAFile
    def initialize(site, path, content, attributes = {})
      super(site, site.source, File.dirname(path), File.basename(path).end_with?(".md") ? "raw.txt" : File.basename(path))
      self.content = content
      self.data = {"layout" => nil, "sitemap" => false, "render_with_liquid" => false, "permalink" => "/#{path}"}.merge(attributes)
    end
  end

  class PaperPages < Jekyll::Generator
    safe true
    priority :normal

    def generate(site)
      papers = site.data.fetch("papers")
      records = papers + site.data.fetch("precursors")
      releases = site.data.fetch("releases")
      # A literature check without paper edits leaves existing sitemap dates intact.
      release = releases.find do |entry|
        !entry["search_refreshed_at"] || %w[added_papers updated_papers removed_papers].any? { |key| !Array(entry[key]).empty? }
      end || releases.first
      # A second release on the same date must retain the day's earlier edits.
      same_day = releases.select { |entry| entry["date"] == release["date"] }
      additions = same_day.flat_map { |entry| Array(entry["added_papers"]) }
      updates = same_day.flat_map { |entry| Array(entry["updated_papers"]) }.map { |change| change.fetch("id") }
      removals = same_day.flat_map { |entry| Array(entry["removed_papers"]) }
      changed_ids = additions | updates
      added_papers = papers.select { |paper| additions.include?(paper["id"]) }
      update_hub_sitemap_dates(site, release.fetch("date").to_s, added_papers, removals)
      publications = site.data.fetch("publications", {})
      publication_bib, publication_csl = [], []
      records.each do |paper|
        raise "Unsafe paper identifier" unless paper.fetch("id").match?(/\A(?:\d{4}\.\d{4,5}|[a-z][a-z0-9]*(?:-[a-z0-9]+)*)\z/)
        dir = "papers/#{paper.fetch('id')}/"
        entry = Literature.record(site, paper)
        publication = publications[paper["id"]]
        site.pages << GeneratedPage.new(site, dir + "index.html", "", {
          "layout" => "paper", "permalink" => "/#{dir}", "sitemap" => true,
          "title" => paper.fetch("title"), "share-description" => paper["summary"] || paper["connection"],
          "paper" => paper, "record" => entry, "publication" => publication,
          "show-avatar" => false, "nav-short" => true,
          "last_modified_at" => (release.fetch("date") if changed_ids.include?(paper["id"]))
        })
        {"record.json" => JSON.pretty_generate(entry) + "\n", "index.md" => Literature.markdown(site, paper),
         "citation.bib" => Literature.bib(site, paper), "citation.csl.json" => JSON.pretty_generate([Literature.csl(site, paper)]) + "\n"}.each do |file, content|
          site.pages << GeneratedPage.new(site, dir + file, content)
        end
        next unless publication

        bib = Literature.bib(site, paper, publication)
        csl = Literature.csl(site, paper, publication)
        publication_bib << bib
        publication_csl << csl
        site.pages << GeneratedPage.new(site, dir + "publication.bib", bib)
        site.pages << GeneratedPage.new(site, dir + "publication.csl.json", JSON.pretty_generate([csl]) + "\n")
      end
      site.pages << GeneratedPage.new(site, "data/publications.bib", "% Available publication citations. For the complete reading list, use papers.bib.\n" + publication_bib.join("\n"))
      site.pages << GeneratedPage.new(site, "data/publications.csl.json", JSON.pretty_generate(publication_csl) + "\n")
      site.data.fetch("methods").each do |method|
        papers = site.data.fetch("papers").select { |paper| paper.fetch("lens").include?(method["id"]) }
        path = "data/topics/#{method.fetch('slug')}"
        metadata = site.data.fetch("meta").slice("version", "updated_at", "search_refreshed_at").merge(
          "last_additions_at" => Literature.last_additions_at(site.data.fetch("releases")),
          "topic_id" => method.fetch("id"), "name" => method.fetch("label"), "definition" => method.fetch("definition"),
          "record_count" => papers.length, "topic_url" => Literature.absolute(site, method.fetch("url")),
          "source_url" => Literature.absolute(site, "/data/papers.json"))
        comparisons = site.data.fetch("comparisons", {}).fetch(method["id"], [])
        demos = site.data.fetch("demos", []).select { |demo| demo.fetch("topic_ids").include?(method.fetch("id")) }
        explanations = site.data.fetch("explanations", []).select { |item| item.fetch("topic_ids").include?(method.fetch("id")) }
        data = {"metadata" => metadata, "comparisons" => comparisons, "demos" => demos,
                "explanations_and_discussion" => explanations, "papers" => papers.map { |paper| Literature.record(site, paper) }}
        text = ["# #{method['label']}", method.fetch("definition"), "Papers are ordered by first public date.",
                "For example: #{method.fetch('example')}",
                "Version #{metadata['version']}; last additions #{metadata['last_additions_at']}; literature checked through #{metadata['search_refreshed_at']}.",
                "[Topic guide](#{metadata['topic_url']}) · [JSON](#{Literature.absolute(site, '/' + path + '.json')})"]
        unless demos.empty?
          text << "## Try it"
          demos.each { |demo| text << Literature.demo_markdown(site, demo) }
        end
        unless comparisons.empty?
          text << "## How the methods connect and differ"
          comparisons.each do |comparison|
            text << Literature.comparison_markdown(site, comparison)
          end
        end
        unless explanations.empty?
          text << "## Explanations and discussion"
          text << explanations.map { |resource| Literature.explanation_markdown(resource) }.join("\n")
        end
        text << "## Papers — oldest first"
        papers.each { |paper| text << Literature.markdown(site, paper).sub(/^# /, "## ").gsub(/^## (Published version|Approaches|Demos|Method comparisons|Explanations and discussion)/, '### \1') }
        site.pages << GeneratedPage.new(site, path + ".json", JSON.pretty_generate(data) + "\n")
        site.pages << GeneratedPage.new(site, path + ".md", text.join("\n\n") + "\n")
      end
    end

    private

    def update_hub_sitemap_dates(site, paper_date, additions, removals)
      added_methods = additions.flat_map { |paper| paper.fetch("lens") }.uniq
      site.pages.each do |page|
        date = paper_date
        changed = case page.url
                  when "/changelog/", "/data/"
                    date = site.data.fetch("releases").first.fetch("date").to_s
                    true # Both display the release version.
                  when "/", "/index.html", "/topics/" then additions.size != removals.size
                  when "/papers/" then additions.any? || removals.any?
                  when "/recent/" then additions.any?
                  else
                    next unless page.data["method_id"]
                    added_methods.include?(page.data["method_id"])
                  end
        # A later edit to the page itself takes precedence. Otherwise publish a
        # date only when the release records a change visible on this page.
        next if page.data["last_modified_at"].to_s >= date
        page.data["last_modified_at"] = changed ? date : nil
      end
    end
  end
end

Liquid::Template.register_filter(Literature::Filters)
