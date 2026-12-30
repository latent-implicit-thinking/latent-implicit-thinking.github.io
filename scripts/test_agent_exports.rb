#!/usr/bin/env ruby
# frozen_string_literal: true

require "cgi"
require "date"
require "json"
require "rexml/document"
require "uri"
require "yaml"
require_relative "public_files"

# Check rendered artifacts, not just the templates that produce them. This also
# runs from validate_corpus.rb, so the deployment gate covers every paper page.
module AgentExports
  module_function

  def load_yaml(root, name)
    YAML.safe_load(File.read(File.join(root, "_data", "#{name}.yml")), permitted_classes: [Date], aliases: false)
  end

  def read_file(root, path, errors)
    File.read(File.join(root, path))
  rescue Errno::ENOENT
    errors << "Agent exports: missing #{path}"
    ""
  end

  def read_json(root, path, errors)
    JSON.parse(read_file(root, path, errors))
  rescue JSON::ParserError => error
    errors << "Agent exports: invalid JSON in #{path}: #{error.message}"
    nil
  end

  def visible_text(html)
    CGI.unescapeHTML(html.gsub(/<(script|style)\b[^>]*>.*?<\/\1>/mi, " ").gsub(/<[^>]*>/, " ")).gsub(/\s+/, " ").strip
  end

  def attributes(html, tag)
    html.scan(/<#{tag}\b([^>]+)>/i).map do |match|
      match.first.scan(/([\w:-]+)\s*=\s*["']([^"']*)["']/).to_h.transform_values { |value| CGI.unescapeHTML(value) }
    end
  end

  def linked?(html, expected_url, base_url)
    path = expected_url.sub(base_url.delete_suffix("/"), "")
    attributes(html, "a").any? { |attrs| [expected_url, path].include?(attrs["href"]) }
  end

  def named_link?(html, url, label, canonical)
    html.scan(/<a\b[^>]*>.*?<\/a>/m).any? do |anchor|
      linked?(anchor, url, canonical) && visible_text(anchor) == label
    end
  end

  def json_ld(html, path, errors)
    html.scan(/<script\s+type="application\/ld\+json"[^>]*>(.*?)<\/script>/m).flatten.flat_map do |content|
      object = JSON.parse(content)
      object.is_a?(Array) ? object : [object]
    rescue JSON::ParserError => error
      errors << "Agent exports: invalid JSON-LD in #{path}: #{error.message}"
      []
    end
  end

  def citations(value)
    value.is_a?(Array) ? value : [value].compact
  end

  def bib_entries(text)
    text.scan(/^@\w+\{([^,]+),\n(.*?)^\}/m).to_h
  end

  def assert(condition, message, errors)
    errors << "Agent exports: #{message}" unless condition
  end

  def dataset_nodes(value)
    case value
    when Hash
      own = Array(value["@type"]).include?("Dataset") ? [value] : []
      own + value.values.flat_map { |child| dataset_nodes(child) }
    when Array
      value.flat_map { |child| dataset_nodes(child) }
    else
      []
    end
  end

  def validate_dataset_metadata(objects, context, errors)
    datasets = dataset_nodes(objects)
    datasets.each_with_index do |dataset, index|
      %w[name description].each do |field|
        value = dataset[field]
        assert(value.is_a?(String) && !value.strip.empty?, "#{context}: Dataset #{index + 1} #{field} must be nonempty text", errors)
      end
    end
    datasets
  end

  def validate_dataset_creator(dataset, canonical, context, errors)
    expected = {"@type" => "Organization", "name" => "Latent & Implicit Thinking (LIT) workshop organizing team",
                "url" => "#{canonical}organizers/"}
    assert(dataset["creator"] == expected, "#{context}: Dataset creator must identify the LIT workshop organizing team and organizers page", errors)
  end

  def validate_dataset_discovery(site_root, meta, errors)
    datasets = %w[index.html data/index.html].map do |path|
      objects = json_ld(read_file(site_root, path, errors), path, errors)
      entries = validate_dataset_metadata(objects, path, errors)
      assert(entries.length == 1, "#{path}: expected exactly one research Dataset", errors)
      dataset = entries.first || {}
      validate_dataset_creator(dataset, meta.fetch("canonical_url"), path, errors)
      dataset
    end
    homepage, downloads = datasets
    datasets.each do |dataset|
      assert(dataset["url"] == "#{meta.fetch('canonical_url')}data/", "Dataset must identify the canonical downloads URL", errors)
      assert(dataset["license"] == meta.fetch("license_url"), "Dataset license differs from the canonical data license", errors)
    end
    assert(homepage["description"] == downloads["description"], "homepage Dataset description differs from the canonical downloads Dataset", errors)
  end

  def validate_dataset_regressions(errors)
    valid = {"@type" => "Dataset", "name" => "Example corpus", "description" => "A research corpus."}
    [valid, valid.reject { |key, _| key == "description" }, valid.merge("description" => nil),
     valid.merge("description" => "  \n"), valid.merge("description" => []), valid.merge("name" => "")].each_with_index do |dataset, index|
      nested = {"@type" => "WebSite", "hasPart" => [{"@type" => "WebPage"}, dataset]}
      observed = []
      found = validate_dataset_metadata([nested], "nested fixture #{index}", observed)
      assert(found == [dataset] && observed.empty? == index.zero?, "Dataset regression #{index}: nested validation did not #{index.zero? ? 'accept' : 'reject'} the fixture", errors)
    end
    graph = {"@graph" => [valid.merge("@type" => ["CreativeWork", "Dataset"])]}
    observed = []
    found = validate_dataset_metadata(graph, "graph fixture", observed)
    assert(found.length == 1 && observed.empty?, "Dataset regression: graph or multiple-type Dataset was not recognized", errors)

    canonical = "https://latent-implicit-thinking.github.io/"
    creator = {"@type" => "Organization", "name" => "Latent & Implicit Thinking (LIT) workshop organizing team",
               "url" => "https://latent-implicit-thinking.github.io/organizers/"}
    creator_cases = [
      ["matching organizing team", creator, true],
      ["missing creator", nil, false],
      ["text instead of object", creator["name"], false],
      ["wrong type", creator.merge("@type" => "Person"), false],
      ["missing name", creator.reject { |key, _| key == "name" }, false],
      ["wrong name", creator.merge("name" => "Another team"), false],
      ["missing URL", creator.reject { |key, _| key == "url" }, false],
      ["wrong URL", creator.merge("url" => "#{canonical}data/"), false],
      ["unexpected field", creator.merge("alternateName" => "Example team"), false]
    ]
    creator_cases.each do |name, value, accepted|
      observed = []
      fixture = value.nil? ? {} : {"creator" => value}
      validate_dataset_creator(fixture, canonical, name, observed)
      assert(observed.empty? == accepted, "Dataset creator regression #{name}: validation did not #{accepted ? 'accept' : 'reject'} the fixture", errors)
    end
  end

  def validate_comparison_sources(comparisons, source_by_id, methods, errors)
    topic_ids = methods.map { |method| method.fetch("id") }
    assert(comparisons.is_a?(Hash), "method comparisons must be grouped by topic", errors)
    return unless comparisons.is_a?(Hash)

    assert((comparisons.keys - topic_ids).empty?, "comparison notes contain unknown topics", errors)
    comparisons.each do |topic_id, notes|
      assert(notes.is_a?(Array) && !notes.empty?, "#{topic_id}: comparisons must be a nonempty array", errors)
      next unless notes.is_a?(Array)

      titles = []
      notes.each_with_index do |note, index|
        context = "#{topic_id} comparison #{index + 1}"
        assert(note.is_a?(Hash), "#{context}: comparison must be an object", errors)
        next unless note.is_a?(Hash)

        %w[title text].each do |field|
          assert(note[field].is_a?(String) && !note[field].strip.empty?, "#{context}: #{field} must be nonempty text", errors)
        end
        titles << note["title"]
        ids, urls, labels = note.values_at("source_ids", "source_urls", "source_labels")
        assert(ids.is_a?(Array) && !ids.empty? && ids.uniq == ids && (ids - source_by_id.keys).empty?, "#{context}: source IDs must be distinct known papers", errors)
        assert(urls.is_a?(Array) && !urls.empty? && urls.uniq == urls, "#{context}: source URLs must be a nonempty distinct array", errors)
        Array(urls).each do |url|
          begin
            parsed = URI.parse(url.to_s)
            assert(url.is_a?(String) && parsed.scheme == "https" && parsed.host && !parsed.host.empty?, "#{context}: source URL must be absolute HTTPS", errors)
          rescue URI::InvalidURIError
            errors << "Agent exports: #{context}: invalid source URL"
          end
        end
        assert(labels.is_a?(Array) && !labels.empty? && labels.all? { |label| label.is_a?(String) && !label.strip.empty? }, "#{context}: source labels must be nonempty text", errors)
        assert(urls.is_a?(Array) && labels.is_a?(Array) && urls.length == labels.length, "#{context}: each source URL must have its own label", errors)
      end
      assert(titles.uniq == titles, "#{topic_id}: comparison titles must be distinct", errors)
    end
  end

  def expected_paper_comparisons(id, comparisons, methods, canonical)
    comparisons.each_with_object([]) do |(topic_id, notes), expected|
      method = methods.find { |item| item.fetch("id") == topic_id }
      notes.each do |note|
        next unless note.fetch("source_ids").include?(id)
        expected << note.merge("topic_id" => topic_id, "topic_label" => method.fetch("label"),
                               "topic_url" => "#{canonical.delete_suffix('/')}#{method.fetch('url')}")
      end
    end
  end

  def validate_comparison_record(record, expected, context, errors)
    if expected.empty?
      assert(!record.key?("method_comparisons"), "#{context}: unrelated paper received method comparisons", errors)
    else
      assert(record["method_comparisons"] == expected, "#{context}: method comparisons differ from source notes or topic metadata", errors)
    end
  end

  def validate_comparison_markdown(expected, markdown, all_titles, source_by_id, canonical, context, errors)
    rendered_titles = markdown.scan(/^\*\*(.+)\*\*$/).flatten.select { |title| all_titles.include?(title) }
    assert(rendered_titles == expected.map { |note| note.fetch("title") }, "#{context}: Markdown omits, duplicates, reorders or adds comparison notes", errors)
    expected.each do |note|
      block = markdown.split(/(?=^\*\*.+\*\*$)/).find { |part| part.start_with?("**#{note.fetch('title')}**\n") }.to_s
      assert(block.include?(note.fetch("text")), "#{context}: Markdown comparison text differs from source", errors)
      note.fetch("source_urls").each_with_index do |url, index|
        assert(block.include?("[#{note.fetch('source_labels')[index]}](#{url})"), "#{context}: comparison source lacks its matching Markdown label and URL", errors)
      end
      note.fetch("source_ids").each do |id|
        assert(block.include?("[#{source_by_id.fetch(id).fetch('title')}](#{canonical}papers/#{id}/)"), "#{context}: comparison omits named Markdown link to paper #{id}", errors)
      end
    end
  end

  def validate_comparison_html(expected, html, source_by_id, canonical, context, errors)
    blocks = html.scan(/<div\b[^>]*class="lit-method-comparison"[^>]*>.*?<\/div>/m)
    assert(blocks.length == expected.length, "#{context}: HTML omits or adds comparison notes", errors)
    expected.each_with_index do |note, index|
      block = blocks[index].to_s
      heading = block[/<h3\b[^>]*>.*?<\/h3>/m].to_s
      assert(visible_text(heading) == note.fetch("title"), "#{context}: comparison heading differs from source or is out of order", errors)
      assert(visible_text(block).include?(note.fetch("text").gsub(/\s+/, " ")), "#{context}: visible comparison text differs from source", errors)
      note.fetch("source_urls").each_with_index do |url, source_index|
        assert(named_link?(block, url, note.fetch("source_labels")[source_index], canonical), "#{context}: comparison source lacks its matching visible label and URL", errors)
      end
      note.fetch("source_ids").each do |id|
        assert(named_link?(block, "#{canonical}papers/#{id}/", source_by_id.fetch(id).fetch("title"), canonical), "#{context}: comparison omits named HTML link to paper #{id}", errors)
      end
    end
  end

  def validate_comparison_regressions(errors)
    canonical = "https://example.test/"
    papers = {"2301.00001" => {"title" => "First paper"}, "2401.00001" => {"title" => "Second paper"}}
    methods = [{"id" => "test-topic", "label" => "Test topic", "url" => "/topics/test/"}]
    note = {"title" => "Two methods", "text" => "A source-backed technical distinction.",
            "source_ids" => papers.keys, "source_urls" => ["https://example.test/first#S3", "https://example.test/second#S3"],
            "source_labels" => ["First paper, §3", "Second paper, §3"]}
    cases = [
      ["valid source", {}, true],
      ["missing title", {"title" => nil}, false],
      ["blank title", {"title" => "  "}, false],
      ["missing text", {"text" => nil}, false],
      ["blank text", {"text" => "\n"}, false],
      ["missing IDs", {"source_ids" => nil}, false],
      ["empty IDs", {"source_ids" => []}, false],
      ["unknown ID", {"source_ids" => ["9901.00001"]}, false],
      ["duplicate IDs", {"source_ids" => ["2301.00001", "2301.00001"]}, false],
      ["missing URLs", {"source_urls" => nil}, false],
      ["empty URLs", {"source_urls" => []}, false],
      ["relative URL", {"source_urls" => ["/source", "https://example.test/second#S3"]}, false],
      ["insecure URL", {"source_urls" => ["http://example.test/first", "https://example.test/second#S3"]}, false],
      ["duplicate URLs", {"source_urls" => ["https://example.test/first", "https://example.test/first"]}, false],
      ["missing labels", {"source_labels" => nil}, false],
      ["blank label", {"source_labels" => [" ", "Second paper, §3"]}, false],
      ["unpaired source label", {"source_labels" => ["First paper, §3"]}, false]
    ]
    cases.each do |name, changes, valid|
      observed = []
      validate_comparison_sources({"test-topic" => [note.merge(changes)]}, papers, methods, observed)
      assert(observed.empty? == valid, "comparison regression #{name}: source validation did not #{valid ? 'accept' : 'reject'} the fixture", errors)
    end

    expected = expected_paper_comparisons("2301.00001", {"test-topic" => [note]}, methods, canonical)
    records = [
      ["matching export", {"method_comparisons" => expected}, expected, true],
      ["changed export text", {"method_comparisons" => [expected.first.merge("text" => "Changed")]}, expected, false],
      ["missing topic metadata", {"method_comparisons" => [note]}, expected, false],
      ["unrelated record", {}, [], true],
      ["unrelated record with notes", {"method_comparisons" => expected}, [], false],
      ["unrelated record with empty field", {"method_comparisons" => []}, [], false]
    ]
    records.each do |name, record, notes, valid|
      observed = []
      validate_comparison_record(record, notes, name, observed)
      assert(observed.empty? == valid, "comparison regression #{name}: record parity did not #{valid ? 'accept' : 'reject'} the fixture", errors)
    end

    source_links = note.fetch("source_urls").each_with_index.map { |url, index| "<a href=\"#{url}\">#{note.fetch('source_labels')[index]}</a>" }.join(" ")
    paper_links = papers.map { |id, paper| "<a href=\"/papers/#{id}/\">#{paper.fetch('title')}</a>" }.join(" ")
    html = "<div class=\"lit-method-comparison\"><h3>#{note.fetch('title')}</h3><p>#{note.fetch('text')}</p>#{source_links}#{paper_links}</div>"
    {"matching HTML" => [html, true], "unnamed HTML source" => [html.sub("First paper, §3", ""), false],
     "wrong HTML source URL" => [html.sub("first#S3", "different#S3"), false],
     "wrong HTML paper link" => [html.sub("/papers/2301.00001/", "/papers/9901.00001/"), false]}.each do |name, (content, valid)|
      observed = []
      validate_comparison_html(expected, content, papers, canonical, name, observed)
      assert(observed.empty? == valid, "comparison regression #{name}: HTML checks did not #{valid ? 'accept' : 'reject'} the fixture", errors)
    end
    markdown = ["**#{note.fetch('title')}**", note.fetch("text"),
                note.fetch("source_urls").each_with_index.map { |url, index| "[#{note.fetch('source_labels')[index]}](#{url})" }.join(" · "),
                papers.map { |id, paper| "[#{paper.fetch('title')}](#{canonical}papers/#{id}/)" }.join(" · ")].join("\n\n")
    {"matching Markdown" => [markdown, true], "missing Markdown note" => [markdown.sub(note.fetch("text"), ""), false],
     "unnamed Markdown source" => [markdown.sub("First paper, §3", ""), false],
     "wrong Markdown paper link" => [markdown.sub("/papers/2301.00001/", "/papers/9901.00001/"), false]}.each do |name, (content, valid)|
      observed = []
      validate_comparison_markdown(expected, content, [note.fetch("title")], papers, canonical, name, observed)
      assert(observed.empty? == valid, "comparison regression #{name}: Markdown checks did not #{valid ? 'accept' : 'reject'} the fixture", errors)
    end
    pinned = "https://arxiv.org/html/2311.01460v1#S2.SS3"
    pinned_note = note.merge("source_urls" => [pinned], "source_labels" => ["2023 proposal, §2.3"])
    pinned_expected = expected_paper_comparisons("2301.00001", {"test-topic" => [pinned_note]}, methods, canonical)
    pinned_html = html.sub(source_links, "<a href=\"#{pinned}\">2023 proposal, §2.3</a>")
    pinned_markdown = markdown.sub(note.fetch("source_urls").each_with_index.map { |url, index| "[#{note.fetch('source_labels')[index]}](#{url})" }.join(" · "), "[2023 proposal, §2.3](#{pinned})")
    [pinned, pinned.sub("v1", ""), pinned.sub("#S2.SS3", ""), "https://arxiv.org/abs/2311.01460"].each_with_index do |url, index|
      observed = []
      validate_comparison_html(pinned_expected, pinned_html.sub(pinned, url), papers, canonical, "pinned source", observed)
      assert(observed.empty? == index.zero?, "comparison regression: HTML must preserve source version and section", errors)
      observed = []
      validate_comparison_markdown(pinned_expected, pinned_markdown.sub(pinned, url), [note.fetch("title")], papers, canonical, "pinned source", observed)
      assert(observed.empty? == index.zero?, "comparison regression: Markdown must preserve source version and section", errors)
    end
  end

  def validate_publication_source(id, publication, record, errors)
    required = %w[title author_names year type container_title url source_url verified_at]
    assert(publication.is_a?(Hash), "#{id}: publication metadata must be an object", errors)
    return unless publication.is_a?(Hash)

    required.each { |field| assert(publication.key?(field) && publication[field] != "", "#{id}: publication lacks #{field}", errors) }
    names = publication["author_names"]
    assert(names.is_a?(Array) && !names.empty? && names.all? { |name| name.is_a?(String) && !name.strip.empty? }, "#{id}: publication authors must be an ordered name array", errors)
    assert(%w[paper-conference article-journal chapter thesis].include?(publication["type"]), "#{id}: unsupported publication type", errors)
    year = publication["year"]
    assert(year.is_a?(Integer) && year >= record.fetch("first_public").to_s[0, 4].to_i && year <= Date.today.year, "#{id}: publication year is not a plausible verified year", errors)
    %w[url source_url].each do |field|
      begin
        parsed = URI.parse(publication[field].to_s)
        assert(parsed.scheme == "https" && parsed.host && !parsed.host.empty?, "#{id}: publication #{field} must be an absolute HTTPS source", errors)
      rescue URI::InvalidURIError
        errors << "Agent exports: #{id}: invalid publication #{field}"
      end
    end
    begin
      checked = Date.iso8601(publication["verified_at"].to_s)
      assert(checked <= Date.today, "#{id}: publication verification is in the future", errors)
    rescue Date::Error
      errors << "Agent exports: #{id}: publication verification date is invalid"
    end
    if publication["doi"]
      assert(publication["doi"].match?(%r{\A10\.\d{4,9}/\S+\z}), "#{id}: publication DOI must be a DOI, not an invented URL", errors)
    end
  end

  def validate_publication_format(id, publication, citation, bib, errors)
    kind = {"paper-conference" => "inproceedings", "article-journal" => "article", "chapter" => "incollection", "thesis" => "phdthesis"}[publication["type"]]
    container = {"article" => "journal", "phdthesis" => "school"}.fetch(kind, "booktitle")
    other_containers = %w[journal booktitle school] - [container]
    assert(citation["type"] == publication["type"], "#{id}: CSL publication type differs", errors)
    assert(kind && bib.start_with?("@#{kind}{"), "#{id}: BibTeX publication type differs", errors)
    title = publication.fetch("container_title").gsub(/[&%_#$]/) { |char| "\\#{char}" }
    assert(bib.include?("#{container} = {#{title}}") && !bib.match?(/^\s*(?:#{other_containers.join('|')})\s*=/), "#{id}: BibTeX publication container differs", errors)
    if publication["type"] == "thesis"
      assert(citation["genre"] == "PhD thesis" && citation["publisher"] == publication["container_title"] && !citation.key?("container-title"), "#{id}: CSL thesis needs its degree and university", errors)
    else
      assert(citation["container-title"] == publication["container_title"] && citation["publisher"] == publication["publisher"], "#{id}: publication venue or publisher differs from verified metadata", errors)
    end
    unless publication.key?("doi")
      assert(!citation.key?("DOI") && !bib.match?(/^\s*doi\s*=/i), "#{id}: citation invented a DOI", errors)
    end
  end

  def arxiv_source?(paper)
    paper.key?("arxiv") || (paper.key?("connection") && paper["id"].to_s.match?(/\A\d{4}\.\d{4,5}\z/) && paper["paper_url"] == "https://arxiv.org/abs/#{paper['id']}")
  end

  def source_arxiv_id(paper)
    paper.fetch("arxiv", paper["id"])
  end

  def preprint_source?(paper)
    arxiv_source?(paper) || paper.key?("preprint")
  end

  def web_publication?(paper)
    paper["source_type"] == "web-publication"
  end

  def source_identifier(paper)
    kind, value = if arxiv_source?(paper)
                    ["arXiv", source_arxiv_id(paper)]
                  elsif paper["doi"]
                    ["DOI", paper["doi"]]
                  else
                    ["URL", paper.fetch("paper_url")]
                  end
    {"@type" => "PropertyValue", "propertyID" => kind, "value" => value}
  end

  def scholarly_authors(paper, profiles = {})
    organizations = Array(paper["organization_authors"])
    paper.fetch("authors", "").split(", ").map do |name|
      author = {"@type" => organizations.include?(name) ? "Organization" : "Person", "name" => name}
      profile = organizations.include?(name) ? nil : profiles[name]
      if profile
        author["url"] = profile.fetch("url")
        author["sameAs"] = profile["same_as"] if profile["same_as"]
      end
      author
    end
  end

  def validate_scholarly_authors(paper, authors, errors, profiles = {})
    if paper.key?("organization_authors")
      organizations = paper["organization_authors"]
      names = paper.fetch("authors").split(", ")
      assert(organizations.is_a?(Array) && !organizations.empty? && organizations.uniq == organizations && (organizations - names).empty?, "#{paper['id']}: organization authors must identify distinct listed authors", errors)
    end
    assert(authors == scholarly_authors(paper, profiles), "#{paper['id']}: structured article authors differ from their names, types or profiles", errors)
  end

  def validate_organization_author_regressions(papers, errors)
    paper = papers.find { |entry| entry["id"] == "2611.11532" }
    return unless paper

    require "jekyll"
    require_relative "../_plugins/paper_pages"
    site = Struct.new(:config, :data).new({"url" => "https://example.org"}, {"precursors" => [], "methods" => []})
    bib = Literature.bib(site, paper)
    assert(bib.include?("author = {{Xiaomi EV}}"), "DriveFoundry regression: BibTeX must preserve the collective author", errors)
    template = File.read(File.expand_path("../_includes/scholarly-article.json", __dir__))
    article = JSON.parse(Liquid::Template.parse(template).render!({"include" => {"paper" => paper}}, filters: [Jekyll::Filters, Literature::Filters]))
    validate_scholarly_authors(paper, article["author"], errors)
    organization = {"@type" => "Organization", "name" => "Xiaomi EV"}
    validate_scholarly_authors(paper, [organization], errors)
    person = {"@type" => "Person", "name" => "Xiaomi EV"}
    observed = []
    validate_scholarly_authors(paper, [person], observed)
    assert(!observed.empty?, "DriveFoundry regression: collective author accepted as a person", errors)
    mixed = paper.merge("authors" => "Xiaomi EV, A. Author")
    validate_scholarly_authors(mixed, [organization, {"@type" => "Person", "name" => "A. Author"}], errors)
    observed = []
    validate_scholarly_authors(paper.merge("organization_authors" => ["Unlisted author"]), [person], observed)
    assert(!observed.empty?, "DriveFoundry regression: unlisted organization accepted", errors)
  end

  def validate_web_publication(paper, publication, errors)
    id = paper.fetch("id")
    %w[title authors venue first_public paper_url].each do |field|
      assert(paper[field].is_a?(String) && !paper[field].strip.empty?, "#{id}: web publication lacks #{field}", errors)
    end
    assert(!arxiv_source?(paper) && !paper.key?("doi") && !paper.key?("preprint") && publication.nil?, "#{id}: web publication cannot mix arXiv, DOI or separate publication identities", errors)
    begin
      url = URI.parse(paper["paper_url"].to_s)
      assert(url.scheme == "https" && url.host && !url.host.empty?, "#{id}: web publication needs its HTTPS primary source", errors)
      date = Date.iso8601(paper.fetch("citation_date", paper["first_public"]).to_s)
      assert(date <= Date.today, "#{id}: web publication date is in the future", errors)
    rescue URI::InvalidURIError, ArgumentError
      errors << "Agent exports: #{id}: invalid web publication URL or date"
    end
  end

  def validate_web_publication_artifacts(paper, record, citation, bib, visible, markdown, errors)
    id = paper.fetch("id")
    date = paper.fetch("citation_date", paper.fetch("first_public"))
    assert(record["source_type"] == "web-publication", "#{id}: JSON loses web publication source type", errors)
    assert(citation["type"] == "webpage" && citation["URL"] == paper["paper_url"] && citation["container-title"] == paper["venue"], "#{id}: CSL loses web publication source", errors)
    assert(citation.dig("issued", "date-parts") == [date.split("-").map(&:to_i)], "#{id}: web publication citation date differs", errors)
    assert((%w[DOI archive number genre] & citation.keys).empty? && !record.key?("doi") && !record.key?("arxiv"), "#{id}: web publication invents an identifier or preprint", errors)
    assert(bib.start_with?("@misc{") && bib.include?("howpublished = {#{paper['venue']}}") && bib.include?("url = {#{paper['paper_url']}}"), "#{id}: BibTeX loses web publication source", errors)
    assert(!bib.match?(/\b(?:doi|eprint|archivePrefix)\s*=/), "#{id}: web publication BibTeX invents a persistent identifier", errors)
    if Literature.openreview_submission?(paper)
      assert(visible.include?(paper["venue"]) && visible.include?("Posted on OpenReview: #{date}"), "#{id}: submission venue or posting date missing", errors)
      assert(markdown.include?("#{paper['venue']}. Posted on OpenReview: #{date}.") && markdown.include?("[BibTeX]"), "#{id}: Markdown loses submission venue, posting date or citation", errors)
      assert(!(visible + markdown).match?(/Published in |Published: |Published version/), "#{id}: submission labeled as published", errors)
    else
      assert(visible.include?(paper["venue"]) && visible.include?("Published: #{date}"), "#{id}: web publication source and date must be visible", errors)
      assert(markdown.include?("Published in #{paper['venue']}: #{date}.") && markdown.include?("[BibTeX]"), "#{id}: Markdown loses web publication source or citation", errors)
    end
  end

  def validate_preprint_source(paper, errors)
    id, preprint = paper.values_at("id", "preprint")
    assert(preprint.is_a?(Hash), "#{id}: preprint metadata must be an object", errors)
    return unless preprint.is_a?(Hash)

    assert((preprint.keys - %w[repository version source_url verified_at]).empty?, "#{id}: preprint metadata has unknown fields", errors)
    %w[repository source_url verified_at].each do |field|
      assert(preprint[field].is_a?(String) && !preprint[field].strip.empty?, "#{id}: preprint lacks #{field}", errors)
    end
    assert(preprint["repository"] != "arXiv", "#{id}: arXiv sources must use arxiv metadata", errors)
    if preprint.key?("version")
      assert(preprint["version"].is_a?(String) && !preprint["version"].strip.empty?, "#{id}: preprint version must be nonempty text", errors)
    end
    assert(paper["doi"].to_s.match?(%r{\A10\.\d{4,9}/\S+\z}), "#{id}: DOI preprint needs its verified DOI", errors)
    [paper["paper_url"], preprint["source_url"]].each do |url|
      begin
        parsed = URI.parse(url.to_s)
        assert(parsed.scheme == "https" && parsed.host && !parsed.host.empty?, "#{id}: preprint sources must be absolute HTTPS URLs", errors)
      rescue URI::InvalidURIError
        errors << "Agent exports: #{id}: invalid preprint source URL"
      end
    end
    begin
      posted = Date.iso8601(paper.fetch("citation_date").to_s)
      first = Date.iso8601(paper.fetch("first_public").to_s)
      checked = Date.iso8601(preprint["verified_at"].to_s)
      assert(first <= posted && posted <= checked && checked <= Date.today, "#{id}: preprint dates must preserve public, posted and verified chronology", errors)
    rescue ArgumentError, KeyError
      errors << "Agent exports: #{id}: DOI preprint needs valid citation and verification dates"
    end
  end

  def validate_doi_preprint_artifacts(paper, record, citation, bib, visible, markdown, errors)
    id, preprint = paper.values_at("id", "preprint")
    assert(record["preprint"] == preprint, "#{id}: exported preprint metadata differs from source", errors)
    assert(citation["type"] == "article" && citation["genre"] == "Preprint" && citation["archive"] == preprint["repository"], "#{id}: DOI preprint citation must not invent a journal or conference", errors)
    assert(citation["DOI"] == paper["doi"] && citation["URL"] == paper["paper_url"] && citation["version"] == preprint["version"], "#{id}: DOI preprint citation identity differs", errors)
    assert(citation.dig("issued", "date-parts") == [paper.fetch("citation_date").split("-").map(&:to_i)], "#{id}: DOI preprint citation must use its posting date", errors)
    assert(!citation.key?("container-title") && !citation.key?("number"), "#{id}: DOI preprint citation contains invented publication or arXiv fields", errors)
    assert(citation.dig("custom", "source_url") == preprint["source_url"] && citation.dig("custom", "verified_at") == preprint["verified_at"], "#{id}: DOI preprint citation lacks checked source details", errors)
    note = "#{preprint['repository']} preprint"
    note += ", version #{preprint['version']}" if preprint["version"]
    escaped_note = note.gsub(/[&%_#$]/) { |char| "\\#{char}" }
    assert(bib.start_with?("@misc{") && bib.include?("note = {#{escaped_note}}") && bib.include?("doi = {#{paper['doi']}}"), "#{id}: DOI preprint BibTeX must identify its repository, version and DOI", errors)
    assert(!bib.match?(/archivePrefix|eprint =|journal =|booktitle =/), "#{id}: DOI preprint BibTeX contains invented source fields", errors)
    assert(visible.include?("#{preprint['repository']} preprint") && visible.include?("Posted: #{paper['citation_date']}") && visible.include?(paper["doi"]), "#{id}: DOI preprint source and posting date must be visible", errors)
    assert(markdown.include?("#{note}: #{paper['citation_date']}") && markdown.include?("[Preprint BibTeX]"), "#{id}: DOI preprint Markdown must label the citation version", errors)
    assert(!visible.match?(/arxiv preprint/i) && !markdown.match?(/ArXiv initial submission/), "#{id}: DOI preprint page invents an arXiv version", errors)
  end

  def full_text_links(paper)
    links = {}
    if arxiv_source?(paper)
      links["PDF"] = "https://arxiv.org/pdf/#{source_arxiv_id(paper)}"
    elsif paper["pdf_url"]
      links["PDF"] = paper["pdf_url"]
    end
    links["HTML"] = paper["html_url"] if paper["html_url"]
    links
  end

  def validate_full_text_record(paper, record, context, errors)
    assert(record["paper_url"] == paper["paper_url"], "#{context}: primary source URL must remain the landing page", errors)
    if paper.key?("pdf_url")
      begin
        parsed = URI.parse(paper["pdf_url"].to_s)
        assert(parsed.scheme == "https" && parsed.host && !parsed.host.empty? && paper["pdf_url"] != paper["paper_url"], "#{context}: explicit PDF must be a separate public HTTPS source", errors)
      rescue URI::InvalidURIError
        errors << "Agent exports: #{context}: invalid explicit PDF URL"
      end
    end
    expected = full_text_links(paper)
    if arxiv_source?(paper) && paper.key?("pdf_url")
      assert(paper["pdf_url"] == expected["PDF"], "#{context}: explicit arXiv PDF must match its paper identifier", errors)
    end
    %w[PDF HTML].each do |label|
      field = "#{label.downcase}_url"
      if expected[label]
        assert(record[field] == expected[label], "#{context}: #{field} differs from the source-specific full-text URL", errors)
      else
        assert(!record.key?(field), "#{context}: #{field} was invented for an unchecked format", errors)
      end
    end
    if paper["html_url"]
      valid_html = web_publication?(paper) ? paper["html_url"] == paper["paper_url"] : arxiv_source?(paper) && paper["html_url"].match?(%r{\Ahttps://arxiv\.org/html/#{Regexp.escape(source_arxiv_id(paper))}(?:v[1-9]\d*)?\z})
      assert(valid_html, "#{context}: HTML link must identify this paper's verified full text", errors)
    end
  end

  def validate_full_text_html(paper, html, context, errors)
    %w[PDF HTML].each do |label|
      expected = full_text_links(paper)[label]
      links = html.scan(/<a\b[^>]*>.*?<\/a>/m).select { |anchor| visible_text(anchor) == "#{label} ↗" }
      urls = links.flat_map { |anchor| attributes(anchor, "a").map { |attrs| attrs["href"] } }
      assert(urls == (expected ? [expected] : []), "#{context}: #{label} link must be separately labeled and use its matching full-text URL", errors)
    end
  end

  def validate_full_text_markdown(paper, markdown, context, errors)
    %w[PDF HTML].each do |label|
      expected = full_text_links(paper)[label]
      urls = markdown.scan(/\[#{label}\]\(([^)]+)\)/).flatten
      assert(urls == (expected ? [expected] : []), "#{context}: Markdown #{label} link must be separately labeled and use its matching full-text URL", errors)
    end
  end

  def validate_full_text_regressions(errors)
    paper = {"id" => "2311.01460", "arxiv" => "2311.01460", "paper_url" => "https://arxiv.org/abs/2311.01460", "html_url" => "https://arxiv.org/html/2311.01460v1"}
    valid = paper.merge("pdf_url" => "https://arxiv.org/pdf/2311.01460")
    doi = {"id" => "journal2026example", "doi" => "10.1234/example", "paper_url" => "https://doi.org/10.1234/example"}
    repository_pdf = doi.merge("pdf_url" => "https://example.org/record/123/files/public%20paper.pdf?download=1")
    {
      "matching formats" => [paper, valid, true],
      "PDF as primary source" => [paper, valid.merge("paper_url" => valid["pdf_url"]), false],
      "legacy PDF suffix" => [paper, valid.merge("pdf_url" => valid["pdf_url"] + ".pdf"), false],
      "wrong PDF identity" => [paper, valid.merge("pdf_url" => "https://arxiv.org/pdf/2405.14838"), false],
      "explicit arXiv PDF override" => [paper.merge("pdf_url" => "https://example.org/other.pdf"), valid, false],
      "missing PDF" => [paper, valid.reject { |key, _| key == "pdf_url" }, false],
      "changed HTML version" => [paper, valid.merge("html_url" => "https://arxiv.org/html/2311.01460"), false],
      "invented HTML" => [paper.reject { |key, _| key == "html_url" }, valid, false],
      "DOI without guessed formats" => [doi, doi, true],
      "DOI with guessed PDF" => [doi, doi.merge("pdf_url" => "https://arxiv.org/pdf/journal2026example"), false],
      "DOI with null PDF" => [doi, doi.merge("pdf_url" => nil), false],
      "verified repository PDF" => [repository_pdf, repository_pdf, true],
      "missing repository PDF" => [repository_pdf, doi, false],
      "wrong repository PDF" => [repository_pdf, repository_pdf.merge("pdf_url" => "https://example.org/other.pdf"), false],
      "repository PDF as primary source" => [repository_pdf, repository_pdf.merge("paper_url" => repository_pdf["pdf_url"]), false],
      "relative repository PDF" => [doi.merge("pdf_url" => "/paper.pdf"), doi.merge("pdf_url" => "/paper.pdf"), false],
      "insecure repository PDF" => [doi.merge("pdf_url" => "http://example.org/paper.pdf"), doi.merge("pdf_url" => "http://example.org/paper.pdf"), false],
      "landing page as PDF" => [doi.merge("pdf_url" => doi["paper_url"]), doi.merge("pdf_url" => doi["paper_url"]), false]
    }.each do |name, (source, record, accepted)|
      observed = []
      validate_full_text_record(source, record, name, observed)
      assert(observed.empty? == accepted, "full-text regression #{name}: record check did not #{accepted ? 'accept' : 'reject'} fixture", errors)
    end
    html = full_text_links(paper).map { |label, url| "<a href=\"#{url}\">#{label} ↗</a>" }.join(" ")
    markdown = full_text_links(paper).map { |label, url| "[#{label}](#{url})" }.join(" · ")
    {"matching links" => [html, markdown, true],
     "unlabeled PDF" => [html.sub("PDF ↗", "Paper ↗"), markdown.sub("[PDF]", "[Paper]"), false],
     "suffix PDF" => [html.sub("/pdf/2311.01460", "/pdf/2311.01460.pdf"), markdown.sub("/pdf/2311.01460", "/pdf/2311.01460.pdf"), false],
     "changed HTML version" => [html.sub("01460v1", "01460v2"), markdown.sub("01460v1", "01460v2"), false]}.each do |name, (html_content, markdown_content, accepted)|
      observed = []
      validate_full_text_html(paper, html_content, name, observed)
      assert(observed.empty? == accepted, "full-text regression #{name}: HTML check did not #{accepted ? 'accept' : 'reject'} fixture", errors)
      observed = []
      validate_full_text_markdown(paper, markdown_content, name, observed)
      assert(observed.empty? == accepted, "full-text regression #{name}: Markdown check did not #{accepted ? 'accept' : 'reject'} fixture", errors)
    end
    url = repository_pdf.fetch("pdf_url")
    {"matching repository PDF" => [url, "PDF", true],
     "wrong repository PDF" => ["https://example.org/other.pdf", "PDF", false],
     "unlabeled repository PDF" => [url, "Paper", false]}.each do |name, (target, label, accepted)|
      observed = []
      validate_full_text_html(repository_pdf, "<a href=\"#{target}\">#{label} ↗</a>", name, observed)
      assert(observed.empty? == accepted, "full-text regression #{name}: HTML link validation differs", errors)
      observed = []
      validate_full_text_markdown(repository_pdf, "[#{label}](#{target})", name, observed)
      assert(observed.empty? == accepted, "full-text regression #{name}: Markdown link validation differs", errors)
    end
  end

  def validate_canonical_source(paper, publication, errors)
    require "jekyll"
    require_relative "../_plugins/paper_pages"
    id = paper.fetch("id")
    assert(PublicFiles.safe_paper_id?(id), "#{id}: unsafe record identifier", errors)
    if paper.key?("source_type")
      assert(web_publication?(paper), "#{id}: unknown paper source type", errors)
      validate_web_publication(paper, publication, errors) if web_publication?(paper)
      return
    end
    if arxiv_source?(paper)
      arxiv = source_arxiv_id(paper)
      # A paper first listed under a stable slug can later appear on arXiv.
      same_record = id == arxiv || (!id.include?(".") && paper["first_public_source"] && paper["citation_date"])
      assert(same_record && arxiv.to_s.match?(/\A\d{4}\.\d{4,5}\z/) && paper["paper_url"] == "https://arxiv.org/abs/#{arxiv}", "#{id}: arXiv identifier and source URL must agree", errors)
      assert(!paper.key?("preprint"), "#{id}: arXiv source cannot also declare non-arXiv preprint metadata", errors)
      return
    end
    if paper.key?("preprint")
      validate_preprint_source(paper, errors)
      return
    end
    validate_publication_source(id, publication, paper, errors)
    return unless publication.is_a?(Hash)

    unless Literature.url_based_publication?(paper, publication)
      assert(paper["doi"].to_s.match?(%r{\A10\.\d{4,9}/\S+\z}) && paper["doi"] == publication["doi"], "#{id}: missing or mismatched publication DOI", errors)
    end
    assert(paper["paper_url"] == publication["url"], "#{id}: publication entry must link to its verified publication", errors)
    assert(paper["title"] == publication["title"] && paper["authors"].to_s.split(", ") == publication["author_names"], "#{id}: publication title and authors must match the publication", errors)
    citation_year = paper.fetch("citation_date", paper["first_public"]).to_s[0, 4].to_i
    # An online-first chapter can predate its volume without an exact print date.
    online_first = publication["type"] == "chapter" && !paper.key?("citation_date") &&
      publication["year"].is_a?(Integer) && citation_year < publication["year"] &&
      %w[first_public_source first_public_note].all? { |field| !paper[field].to_s.strip.empty? }
    assert(online_first || citation_year == publication["year"], "#{id}: publication citation date must match publication year", errors)
  end

  def validate_citation_source_regressions(errors)
    paper = {"id" => "journal2026example", "title" => "Journal example", "authors" => "A. Author", "first_public" => "2026-01-01", "doi" => "10.1234/example", "paper_url" => "https://doi.org/10.1234/example"}
    publication = {"title" => paper["title"], "author_names" => ["A. Author"], "year" => 2026, "type" => "article-journal", "container_title" => "Example Journal", "doi" => paper["doi"], "url" => paper["paper_url"], "source_url" => paper["paper_url"], "verified_at" => "2026-01-01"}
    archived = {"id" => "smith2025example", "first_public_source" => "https://example.org/paper", "citation_date" => "2026-01-01",
                "arxiv" => "2601.00001", "paper_url" => "https://arxiv.org/abs/2601.00001"}
    {
      "verified DOI source" => [paper, publication, true],
      "missing verified publication" => [paper, nil, false],
      "missing DOI" => [paper.reject { |key, _| key == "doi" }, publication, false],
      "wrong publication DOI" => [paper, publication.merge("doi" => "10.1234/other"), false],
      "wrong publication author" => [paper, publication.merge("author_names" => ["Other Author"]), false],
      "wrong publication URL" => [paper, publication.merge("url" => "https://example.org/other"), false],
      "invented arXiv ID" => [paper.merge("arxiv" => "2601.00001"), publication, false],
      "unsafe slug" => [paper.merge("id" => "../journal2026example"), publication, false],
      "arXiv source" => [{"id" => "2601.00001", "arxiv" => "2601.00001", "paper_url" => "https://arxiv.org/abs/2601.00001"}, nil, true],
      "prior web record" => [archived, nil, true],
      "wrong arXiv URL for prior web record" => [archived.merge("paper_url" => "https://arxiv.org/abs/2601.00002"), nil, false],
      "conflicting arXiv IDs" => [archived.merge("id" => "2601.00002"), nil, false],
      "legacy arXiv precursor" => [{"id" => "2601.00001", "connection" => "Background", "paper_url" => "https://arxiv.org/abs/2601.00001"}, nil, true]
    }.each do |name, (record, pub, valid)|
      observed = []
      validate_canonical_source(record, pub, observed)
      assert(observed.empty? == valid, "citation source regression #{name}: did not #{valid ? 'accept' : 'reject'} fixture", errors)
    end
    ["../escape", "/absolute", "a/b", "a\\b", "a..b", "a%2fb", "a\nb", "A-title", "-title", "title-"].each do |id|
      assert(!PublicFiles.safe_paper_id?(id), "unsafe record path accepted: #{id.inspect}", errors)
    end
  end

  def validate_chapter_citation_regressions(errors)
    require "jekyll"
    require_relative "../_plugins/paper_pages"
    paper = {"id" => "chapter2026example", "title" => "A Chapter", "authors" => "A. Author, B. Author", "first_public" => "2025-01-05", "citation_date" => "2026-09-29", "doi" => "10.1234/book_2", "paper_url" => "https://example.org/manuscript"}
    publication = {"title" => paper["title"], "author_names" => ["A. Author", "B. Author"], "year" => 2026, "type" => "chapter", "container_title" => "An Edited Book", "pages" => "349-383", "doi" => paper["doi"], "url" => paper["paper_url"], "source_url" => "https://doi.org/10.1234/book_2", "verified_at" => "2026-09-29"}
    site = Struct.new(:config, :data).new({"url" => "https://example.org"}, {"precursors" => [], "methods" => [], "publications" => {paper["id"] => publication}})
    validate_canonical_source(paper, publication, errors)
    online = paper.reject { |field, _| field == "citation_date" }.merge(
      "first_public_source" => publication["source_url"], "first_public_note" => "Published online in 2025."
    )
    validate_canonical_source(online, publication, errors)
    [online.reject { |field, _| field == "first_public_source" }, online.merge("citation_date" => "2024-01-05")].each do |invalid|
      observed = []
      validate_canonical_source(invalid, publication, observed)
      assert(!observed.empty?, "chapter accepted an undocumented or inconsistent date", errors)
    end
    citation = Literature.csl(site, paper)
    bib = Literature.bib(site, paper)
    validate_publication_format(paper["id"], publication, citation, bib, errors)
    assert(citation["author"] == publication["author_names"].map { |name| {"literal" => name} } && citation["container-title"] == "An Edited Book" && citation["page"] == "349-383", "chapter generator lost authors, book title or pages", errors)
    assert(citation.dig("issued", "date-parts") == [[2026]] && citation.dig("custom", "first_public") == "2025-01-05", "chapter generator confused manuscript chronology with publication year", errors)
    assert(citation["DOI"] == paper["doi"] && citation["URL"] == paper["paper_url"] && !citation.key?("archive") && !citation.key?("genre"), "chapter generator changed publication identity or public manuscript URL", errors)
    %w[author pages doi url].each do |field|
      value = field == "author" ? "A. Author and B. Author" : (field == "url" ? paper["paper_url"] : publication[field])
      assert(bib.include?("#{field} = {#{value}}"), "chapter BibTeX lost #{field}", errors)
    end
    [
      [citation.merge("type" => "article-journal"), bib],
      [citation, bib.sub("@incollection", "@article")],
      [citation, bib.sub("@incollection", "@inproceedings")],
      [citation, bib.sub("booktitle =", "journal =")]
    ].each do |wrong_csl, wrong_bib|
      observed = []
      validate_publication_format(paper["id"], publication, wrong_csl, wrong_bib, observed)
      assert(!observed.empty?, "chapter format validator accepted a journal or conference citation", errors)
    end
  end

  def validate_proceedings_and_thesis_regressions(errors)
    require "jekyll"
    require_relative "../_plugins/paper_pages"
    paper = {"id" => "author2026paper", "title" => "A Paper", "authors" => "A. Author", "first_public" => "2025-10-08", "citation_date" => "2026-04-20", "paper_url" => "https://example.org/proceedings/paper"}
    publication = {"title" => paper["title"], "author_names" => ["A. Author"], "year" => 2026, "type" => "paper-conference", "container_title" => "Example Conference", "pages" => "17-28", "url" => paper["paper_url"], "source_url" => paper["paper_url"], "verified_at" => "2026-04-20"}
    site = Struct.new(:config, :data).new({"url" => "https://example.org"}, {"precursors" => [], "methods" => [], "publications" => {paper["id"] => publication}})
    validate_canonical_source(paper, publication, errors)
    citation, bib = Literature.csl(site, paper), Literature.bib(site, paper)
    validate_publication_format(paper["id"], publication, citation, bib, errors)
    assert(citation["URL"] == paper["paper_url"] && bib.include?("url = {#{paper['paper_url']}}") && source_identifier(paper)["value"] == paper["paper_url"], "proceedings URL lost", errors)
    assert(citation["page"] == "17-28" && citation.dig("issued", "date-parts") == [[2026]] && citation.dig("custom", "first_public") == "2025-10-08", "proceedings pages or chronology lost", errors)
    [publication.merge("url" => "https://example.org/other"), publication.merge("type" => "article-journal"), publication.merge("doi" => "10.1234/unmatched")].each do |bad|
      observed = []
      validate_canonical_source(paper, bad, observed)
      assert(!observed.empty?, "accepted unverified publication identity", errors)
    end

    journal = publication.merge("type" => "article-journal", "container_title" => "Example Journal", "issue" => "3")
    site.data["publications"][paper["id"]] = journal
    validate_canonical_source(paper, journal, errors)
    citation, bib = Literature.csl(site, paper), Literature.bib(site, paper)
    validate_publication_format(paper["id"], journal, citation, bib, errors)
    assert(citation["issue"] == "3" && citation["page"] == "17-28" && citation["URL"] == paper["paper_url"] &&
           bib.include?("number = {3}") && bib.include?("url = {#{paper['paper_url']}}"), "journal issue, pages or URL lost", errors)
    [journal.merge("pages" => ""), journal.merge("source_url" => "https://example.org/other")].each do |bad|
      observed = []
      validate_canonical_source(paper, bad, observed)
      assert(!observed.empty?, "accepted incomplete journal source", errors)
    end
    site.data["publications"][paper["id"]] = publication

    paper["doi"] = "10.1234/thesis"
    publication.merge!("type" => "thesis", "container_title" => "Example University", "doi" => paper["doi"])
    publication.delete("pages")
    validate_canonical_source(paper, publication, errors)
    citation, bib = Literature.csl(site, paper), Literature.bib(site, paper)
    validate_publication_format(paper["id"], publication, citation, bib, errors)
    assert(citation["DOI"] == paper["doi"] && !citation.key?("page") && !bib.include?("pages ="), "thesis DOI or pagination differs", errors)
  end

  def validate_doi_preprint_regressions(errors)
    source = {"repository" => "Example Repository", "version" => "1", "source_url" => "https://example.org/preprint/v1", "verified_at" => "2026-01-03"}
    paper = {"id" => "preprint2026example", "title" => "Preprint example", "authors" => "A. Author", "first_public" => "2026-01-01", "citation_date" => "2026-01-02", "doi" => "10.1234/preprint.v1", "paper_url" => "https://example.org/preprint", "preprint" => source}
    {
      "verified DOI preprint" => [paper, true],
      "missing source object" => [paper.merge("preprint" => nil), false],
      "missing repository" => [paper.merge("preprint" => source.reject { |key, _| key == "repository" }), false],
      "blank repository" => [paper.merge("preprint" => source.merge("repository" => " ")), false],
      "invalid source URL" => [paper.merge("preprint" => source.merge("source_url" => "/v1")), false],
      "invalid verification date" => [paper.merge("preprint" => source.merge("verified_at" => "unknown")), false],
      "missing citation date" => [paper.reject { |key, _| key == "citation_date" }, false],
      "posting before first public" => [paper.merge("citation_date" => "2025-12-31"), false],
      "posting after verification" => [paper.merge("citation_date" => "2026-01-04"), false],
      "missing DOI" => [paper.reject { |key, _| key == "doi" }, false],
      "arXiv conflict" => [paper.merge("id" => "2601.00001", "arxiv" => "2601.00001", "paper_url" => "https://arxiv.org/abs/2601.00001"), false]
    }.each do |name, (value, accepted)|
      observed = []
      validate_canonical_source(value, nil, observed)
      assert(observed.empty? == accepted, "DOI preprint source regression #{name}: did not #{accepted ? 'accept' : 'reject'} fixture", errors)
    end
    citation = {"type" => "article", "genre" => "Preprint", "archive" => source["repository"], "DOI" => paper["doi"], "URL" => paper["paper_url"], "version" => "1", "issued" => {"date-parts" => [[2026, 1, 2]]}, "custom" => source.slice("source_url", "verified_at")}
    bib = "@misc{example,\n  note = {Example Repository preprint, version 1},\n  doi = {10.1234/preprint.v1}\n}"
    visible = "Example Repository preprint Posted: 2026-01-02 DOI: 10.1234/preprint.v1"
    markdown = "Example Repository preprint, version 1: 2026-01-02.\n[Preprint BibTeX](citation.bib)"
    cases = [
      ["correct artifacts", citation, bib, visible, markdown, true],
      ["journal mislabel", citation.merge("type" => "article-journal"), bib, visible, markdown, false],
      ["wrong posting date", citation.merge("issued" => {"date-parts" => [[2026, 1, 1]]}), bib, visible, markdown, false],
      ["wrong DOI", citation.merge("DOI" => "10.1234/other"), bib, visible, markdown, false],
      ["missing version", citation.reject { |key, _| key == "version" }, bib, visible, markdown, false],
      ["journal BibTeX", citation, bib.sub("@misc", "@article"), visible, markdown, false],
      ["invented arXiv", citation.merge("number" => "arXiv:2601.00001"), bib, visible, markdown, false],
      ["missing visible preprint", citation, bib, "Published version", markdown, false],
      ["missing Markdown preprint", citation, bib, visible, "Published version", false]
    ]
    cases.each do |name, value, bib_text, html_text, md_text, accepted|
      observed = []
      validate_doi_preprint_artifacts(paper, paper, value, bib_text, html_text, md_text, observed)
      assert(observed.empty? == accepted, "DOI preprint artifact regression #{name}: did not #{accepted ? 'accept' : 'reject'} fixture", errors)
    end
  end

  def validate_web_publication_regressions(errors)
    require "jekyll"
    require_relative "../_plugins/paper_pages"
    paper = {"id" => "web2026example", "source_type" => "web-publication", "title" => "A Research Article", "authors" => "A. Author, B. Author", "venue" => "Research Series", "first_public" => "2026-01-02", "paper_url" => "https://example.org/research", "html_url" => "https://example.org/research", "summary" => "A study of internal computation."}
    {
      "web source without DOI" => [paper, nil, true],
      "missing source type" => [paper.reject { |key, _| key == "source_type" }, nil, false],
      "unknown source type" => [paper.merge("source_type" => "website"), nil, false],
      "missing venue" => [paper.reject { |key, _| key == "venue" }, nil, false],
      "invalid date" => [paper.merge("first_public" => "2026-02-30"), nil, false],
      "non-HTTPS source" => [paper.merge("paper_url" => "file:///article"), nil, false],
      "invented DOI" => [paper.merge("doi" => "10.1234/example"), nil, false],
      "conflicting preprint" => [paper.merge("preprint" => {}), nil, false],
      "conflicting publication" => [paper, {}, false],
      "conflicting arXiv" => [paper.merge("arxiv" => "2601.00001"), nil, false]
    }.each do |name, (source, publication, accepted)|
      observed = []
      validate_canonical_source(source, publication, observed)
      assert(observed.empty? == accepted, "web-publication regression #{name}: unexpected validation result", errors)
    end
    site = Struct.new(:config, :data).new({"url" => "https://example.org"}, {"precursors" => [], "methods" => [], "meta" => {"version" => "test", "search_refreshed_at" => "2026-01-02"}})
    record = Literature.record(site, paper)
    citation = Literature.csl(site, paper)
    bib = Literature.bib(site, paper)
    markdown = Literature.markdown(site, paper)
    visible = "Research Series Published: 2026-01-02"
    validate_web_publication_artifacts(paper, record, citation, bib, visible, markdown, errors)
    validate_full_text_record(paper, record, "web publication", errors)
    assert(citation["author"] == [{"literal" => "A. Author"}, {"literal" => "B. Author"}] && citation["title"] == paper["title"], "web-publication generator lost ordered authors or title", errors)
    assert(source_identifier(paper) == {"@type" => "PropertyValue", "propertyID" => "URL", "value" => paper["paper_url"]}, "web publication must use its source URL as identifier", errors)
    {
      "lost source type" => [record.reject { |key, _| key == "source_type" }, citation, bib, visible, markdown],
      "invented CSL DOI" => [record, citation.merge("DOI" => "10.1234/example"), bib, visible, markdown],
      "wrong citation date" => [record, citation.merge("issued" => {"date-parts" => [[2026]]}), bib, visible, markdown],
      "invented BibTeX arXiv" => [record, citation, bib + "eprint = {2601.00001}", visible, markdown],
      "missing visible date" => [record, citation, bib, "Research Series", markdown],
      "missing Markdown source" => [record, citation, bib, visible, markdown.sub("Published in Research Series: 2026-01-02.", "")]
    }.each do |name, artifacts|
      observed = []
      validate_web_publication_artifacts(paper, *artifacts, observed)
      assert(!observed.empty?, "web-publication regression #{name}: broken artifact accepted", errors)
    end
  end

  def validate_freshness(repo_root, site_root, errors)
    require "jekyll"
    require_relative "../_plugins/paper_pages"
    releases = load_yaml(repo_root, "releases")
    checked = load_yaml(repo_root, "meta").fetch("search_refreshed_at")
    checks = releases.map { |entry| entry["search_refreshed_at"] }.compact
    assert(checks.first == checked, "literature check differs from release history", errors)
    assert(checks == checks.sort.reverse, "literature check moved backwards", errors)
    assert(releases.all? { |entry| entry["search_refreshed_at"].to_s <= entry["date"].to_s }, "literature check is later than its release", errors)
    check_date = Date.iso8601(checked).strftime("%B %-d, %Y")
    assert(visible_text(read_file(site_root, "data/index.html", errors)).include?("Literature checked through #{check_date}"), "downloads page has a stale literature check", errors)
    {"data/papers.json" => "metadata", "data/ontology.json" => "scope"}.each do |path, section|
      data = read_json(site_root, path, errors)
      assert(data.is_a?(Hash) && data.dig(section, "search_refreshed_at") == checked, "#{path}: stale literature check", errors)
    end
    {"llms.txt" => "Literature checked through: ", "data/reading-list.md" => "literature checked through ",
     "data/zh/reading-guide.md" => "文献核查至："}.each do |path, label|
      assert(read_file(site_root, path, errors).include?(label + checked), "#{path}: stale literature check", errors)
    end
    expected = releases.select { |release| !Array(release["added_papers"]).empty? }.map { |release| release.fetch("date").to_s }.max
    # A later site edit or removal must not announce a new addition.
    older = {"date" => "2026-10-01", "added_papers" => ["2301.00001"]}
    edits = [{"date" => "2026-10-03", "added_papers" => [], "updated_papers" => [{"id" => "2301.00001"}]},
             {"date" => "2026-10-02", "removed_papers" => ["2301.00002"]}]
    assert(Literature.last_additions_at(edits + [older]) == "2026-10-01", "last additions advanced on an edit-only release", errors)
    assert(Literature.last_additions_at([older] + edits) == "2026-10-01", "last additions depends on release order", errors)
    assert(Literature.last_additions_at(edits).nil?, "a release without additions invented an additions date", errors)
    newer = {"date" => "2026-10-04", "added_papers" => ["2301.00003"]}
    assert(Literature.last_additions_at([newer] + edits + [older]) == "2026-10-04", "a paper addition did not advance the date", errors)
    return unless expected

    long_date = Date.iso8601(expected).strftime("%B %-d, %Y")
    %w[index.html papers/index.html recent/index.html data/index.html].each do |path|
      html = read_file(site_root, path, errors)
      assert(visible_text(html).include?("Last additions: #{long_date}"), "#{path}: latest additions date is missing or stale", errors)
    end
    chinese = read_file(site_root, "zh/index.html", errors)
    assert(visible_text(chinese).match?(/最近收录：\s*#{Regexp.escape(expected)}/), "Chinese overview: latest additions date is missing or stale", errors)
    {"data/papers.json" => "metadata", "data/navigation.json" => nil, "data/changes.json" => nil}.each do |path, section|
      data = read_json(site_root, path, errors)
      metadata = section && data.is_a?(Hash) ? data[section] : data
      assert(metadata.is_a?(Hash) && metadata["last_additions_at"] == expected, "#{path}: additions date differs from release history", errors)
    end
    %w[llms.txt data/reading-list.md].each do |path|
      text = read_file(site_root, path, errors)
      assert(text.match?(/Last additions:? #{Regexp.escape(expected)}/), "#{path}: additions date is missing or stale", errors)
    end
    assert(read_file(site_root, "data/zh/reading-guide.md", errors).include?("最近收录：#{expected}"), "Chinese reading guide: additions date is missing or stale", errors)
    load_yaml(repo_root, "methods").each do |method|
      path = "data/topics/#{method.fetch('slug')}"
      data = read_json(site_root, path + ".json", errors)
      assert(data.is_a?(Hash) && data.dig("metadata", "last_additions_at") == expected, "#{path}: topic JSON additions date differs from release history", errors)
      assert(read_file(site_root, path + ".md", errors).include?("last additions #{expected}"), "#{path}: topic Markdown additions date differs from release history", errors)
    end
  end

  def validate(repo_root, site_root)
    errors = []
    validate_comparison_regressions(errors)
    validate_dataset_regressions(errors)
    validate_citation_source_regressions(errors)
    validate_chapter_citation_regressions(errors)
    validate_proceedings_and_thesis_regressions(errors)
    validate_doi_preprint_regressions(errors)
    validate_web_publication_regressions(errors)
    validate_full_text_regressions(errors)
    validate_freshness(repo_root, site_root, errors)
    papers = load_yaml(repo_root, "papers")
    validate_organization_author_regressions(papers, errors)
    precursors = load_yaml(repo_root, "precursors")
    methods = load_yaml(repo_root, "methods")
    meta = load_yaml(repo_root, "meta")
    publications = load_yaml(repo_root, "publications") || {}
    author_profiles = load_yaml(repo_root, "authors")
    comparisons = load_yaml(repo_root, "comparisons") || {}
    demos = load_yaml(repo_root, "demos") || []
    records = papers + precursors
    author_profiles.each do |name, profile|
      assert(records.any? { |paper| paper.fetch("authors").split(", ").include?(name) }, "author profile #{name}: no exact paper author match", errors)
      assert((profile.keys - %w[url same_as]).empty?, "author profile #{name}: unexpected fields", errors)
      ([profile["url"]] + Array(profile["same_as"])).each do |url|
        assert(url.is_a?(String) && url.match?(%r{\Ahttps://[^\s<>\"]+\z}), "author profile #{name}: invalid public URL", errors)
      end
    end
    profile_site = Struct.new(:data).new({"authors" => author_profiles})
    ["Deng", "Yiyun Deng", "Yuntian Deng Jr."].each do |name|
      assert(Literature.author_html(profile_site, name) == name, "surname or partial author name was linked", errors)
    end
    assert(Literature.author_html(profile_site, "A & B <C>") == "A &amp; B &lt;C&gt;", "unlinked author text was not escaped", errors)
    source_by_id = records.each_with_object({}) { |paper, hash| hash[paper.fetch("id")] = paper }
    canonical = meta.fetch("canonical_url")
    validate_dataset_discovery(site_root, meta, errors)
    corpus = read_json(site_root, "data/papers.json", errors)
    return errors unless corpus.is_a?(Hash)

    generated_records = Array(corpus["papers"]) + Array(corpus["precursors"])
    generated_by_id = generated_records.each_with_object({}) { |paper, hash| hash[paper.fetch("id")] = paper }
    aggregate_csl = citations(read_json(site_root, "data/papers.csl.json", errors))
    aggregate_bib = bib_entries(read_file(site_root, "data/papers.bib", errors))
    publication_csl = citations(read_json(site_root, "data/publications.csl.json", errors))
    publication_bib_text = read_file(site_root, "data/publications.bib", errors)
    publication_bib = bib_entries(publication_bib_text)
    old_index = read_file(site_root, "papers/index.html", errors)
    full_markdown = read_file(site_root, "data/reading-list.md", errors)
    recent_html = read_file(site_root, "recent/index.html", errors)
    sitemap = read_file(site_root, "sitemap.xml", errors)
    sitemap_urls = []
    begin
      sitemap_document = REXML::Document.new(sitemap)
      REXML::XPath.each(sitemap_document, "//*[local-name()='loc']") { |element| sitemap_urls << element.text }
    rescue REXML::ParseException => error
      errors << "Agent exports: invalid sitemap: #{error.message}"
    end

    assert((publications.keys - source_by_id.keys).empty?, "publication metadata contains unknown paper IDs", errors)
    assert(publication_csl.length == publications.length && publication_bib.length == publications.length, "aggregate publication citations do not cover exactly the verified subset", errors)
    before_comparison_validation = errors.length
    validate_comparison_sources(comparisons, source_by_id, methods, errors)
    return errors unless errors.length == before_comparison_validation
    comparison_titles = comparisons.values.flatten.map { |note| note.fetch("title") }
    validate_demo_sources(demos, source_by_id, methods, errors)
    validate_demo_discovery(demos, site_root, canonical, errors)
    validate_history_discovery(repo_root, site_root, canonical, errors)
    validate_alias_sources(source_by_id, errors)
    validate_proposal_discovery(source_by_id, comparisons, site_root, errors)

    records.each_with_index do |paper, index|
      id = paper.fetch("id")
      validate_canonical_source(paper, publications[id], errors)
      preprint = preprint_source?(paper)
      collection = index < papers.length ? "core" : "precursor"
      prefix = collection == "core" ? "paper-" : "precursor-"
      citation_key = "lit_#{collection == 'precursor' ? 'precursor_' : ''}#{id.tr('.', '_')}"
      path = "papers/#{id}"
      url = "#{canonical}#{path}/"
      expected_legacy = "#{canonical}papers/##{prefix}#{id.tr('.', '-')}"
      record = read_json(site_root, "#{path}/record.json", errors)
      html = read_file(site_root, "#{path}/index.html", errors)
      markdown = read_file(site_root, "#{path}/index.md", errors)
      assert(markdown.include?("literature checked through #{meta.fetch('search_refreshed_at')}."), "#{id}: stale Markdown literature check", errors)
      bib = read_file(site_root, "#{path}/citation.bib", errors)
      csl = citations(read_json(site_root, "#{path}/citation.csl.json", errors))
      authors = paper.fetch("authors").split(", ")
      summary = paper.fetch("summary", paper["connection"])

      assert(record == generated_by_id[id], "#{id}: standalone record differs from aggregate corpus", errors)
      assert(record.is_a?(Hash) && record["record_url"] == url && record["legacy_record_url"] == expected_legacy, "#{id}: new or legacy record address is incorrect", errors)
      next unless record.is_a?(Hash)

      expected_profiles = authors.select { |name| author_profiles.key?(name) && !Array(paper["organization_authors"]).include?(name) }.map { |name| {"name" => name}.merge(author_profiles.fetch(name)) }
      assert(record.fetch("author_profiles", []) == expected_profiles, "#{id}: author profile identity or order differs", errors)
      byline = html[/<p class="lit-paper-authors">(.*?)<\/p>/m, 1].to_s
      expected_links = expected_profiles.map { |profile| profile.fetch("url") }
      assert(attributes(byline, "a").map { |link| link["href"] } == expected_links, "#{id}: visible byline profile links differ", errors)
      expected_profiles.each do |profile|
        assert(markdown.include?("[#{profile['name']}](#{profile['url']})"), "#{id}: Markdown author profile is missing", errors)
      end

      validate_full_text_record(paper, record, id, errors)
      validate_full_text_html(paper, html, id, errors)
      validate_full_text_markdown(paper, markdown, id, errors)
      {"json_url" => "record.json", "markdown_url" => "index.md", "bibtex_url" => "citation.bib", "csl_url" => "citation.csl.json"}.each do |field, filename|
        assert(record.is_a?(Hash) && record[field] == "#{url}#{filename}", "#{id}: record does not advertise its #{filename} endpoint", errors)
      end
      assert(old_index.include?("id=\"#{prefix}#{id.tr('.', '-')}\""), "#{id}: original deep link no longer resolves", errors)
      assert(sitemap_urls.count(url) == 1, "#{id}: paper page must have one sitemap entry", errors)
      canonical_links = attributes(html, "link").select { |attrs| attrs["rel"] == "canonical" }
      assert(canonical_links.length == 1 && canonical_links.first["href"] == url, "#{id}: paper page canonical URL is not its permanent record", errors)
      assert(html.scan(/<h1\b/i).length == 1 && visible_text(html[/<h1\b[^>]*>.*?<\/h1>/m].to_s) == paper["title"], "#{id}: paper title is not the visible page heading", errors)
      visible = visible_text(html)
      [paper["title"], summary, *authors].each do |text|
        assert(visible.include?(text.gsub(/\s+/, " ")), "#{id}: visible paper page omits title, summary or an author", errors)
      end
      assert(linked?(html, paper["paper_url"], canonical), "#{id}: paper page lacks the primary-source link", errors)
      %w[record.json index.md citation.bib citation.csl.json].each do |filename|
        assert(linked?(html, "#{url}#{filename}", canonical), "#{id}: paper page does not expose #{filename}", errors)
      end
      assert(markdown.start_with?("# ") && !markdown.match?(/<(?:html|head|body)\b/i), "#{id}: Markdown export was converted to HTML", errors)
      [paper["title"], *authors, summary, paper["paper_url"], url, paper["first_public"]].each do |text|
        assert(markdown.include?(text.to_s), "#{id}: Markdown omits an essential record field", errors)
      end
      assert(csl.length == 1 && csl.first == aggregate_csl.find { |item| item["id"] == citation_key }, "#{id}: standalone CSL differs from the aggregate citation", errors)
      assert(csl.length == 1 && csl.first["title"] == paper["title"], "#{id}: citation title must remain the original paper title", errors)
      entries = bib_entries(bib)
      assert(entries.keys == [citation_key] && entries[citation_key] == aggregate_bib[citation_key], "#{id}: standalone BibTeX differs from aggregate citation", errors)
      expected_comparisons = expected_paper_comparisons(id, comparisons, methods, canonical)
      if web_publication?(paper)
        validate_web_publication_artifacts(paper, record, csl.first || {}, bib, visible, markdown, errors)
      elsif paper["preprint"]
        validate_doi_preprint_artifacts(paper, record, csl.first || {}, bib, visible, markdown, errors)
      elsif !preprint
        published = publication_csl.find { |item| item["id"] == citation_key + "_published" }
        assert(published && csl.first && csl.first.reject { |key, _| key == "id" } == published.reject { |key, _| key == "id" }, "#{id}: publication canonical CSL differs from verified publication", errors)
        assert(entries[citation_key] == publication_bib[citation_key + "_published"], "#{id}: publication canonical BibTeX differs from verified publication", errors)
        validate_publication_format(id, publications.fetch(id), csl.first || {}, bib, errors)
        # Proceedings-only papers can compare methods with papers on arXiv.
        citation_text = markdown.dup
        expected_comparisons.each do |note|
          note.fetch("source_urls").each_with_index do |url, index|
            citation_text.sub!("[#{note.fetch('source_labels')[index]}](#{url})", "")
          end
        end
        assert(!visible.match?(/arxiv|preprint citation/i) && !citation_text.match?(/arxiv|\[Preprint (?:BibTeX|CSL-JSON)\]/i), "#{id}: publication page invents an arXiv/preprint version", errors)
        assert(!bib.include?("archivePrefix") && !bib.include?("eprint =") && csl.first && !csl.first.key?("archive") && csl.first["genre"] != "Preprint", "#{id}: publication citations contain preprint fields", errors)
      end
      related_terms = paper.fetch("related_terms", [])
      assert(record.fetch("related_terms", []) == related_terms, "#{id}: exported related terms differ from source", errors)
      row = old_index[/<article\b[^>]*id="#{Regexp.escape(prefix + id.tr('.', '-'))}"[^>]*>.*?<\/article>/m].to_s
      full_entry = full_markdown.split(/^### /).find { |entry| entry.start_with?("#{paper['first_public']} — #{paper['title']}\n") }.to_s
      validate_full_text_html(paper, row, "#{id} full list", errors)
      validate_full_text_markdown(paper, full_entry, "#{id} full list", errors)
      if paper["added_at"]
        recent_row = recent_html.scan(/<article\b[^>]*>.*?<\/article>/m).find { |entry| linked?(entry, paper["paper_url"], canonical) }.to_s
        validate_full_text_html(paper, recent_row, "#{id} recent additions", errors)
      end
      validate_comparison_record(record, expected_comparisons, id, errors)
      validate_comparison_html(expected_comparisons, html, source_by_id, canonical, id, errors)
      validate_comparison_markdown(expected_comparisons, markdown, comparison_titles, source_by_id, canonical, id, errors)
      validate_comparison_markdown(expected_comparisons, full_entry, comparison_titles, source_by_id, canonical, "#{id} full reading list", errors)
      if expected_comparisons.empty?
        assert(!html.include?('class="lit-section lit-paper-comparisons"') && !markdown.include?("## Method comparisons"), "#{id}: unrelated paper received a comparisons section", errors)
      else
        assert(markdown.scan(/^## Method comparisons$/).length == 1, "#{id}: comparisons need one second-level Markdown heading", errors)
        assert(html.include?('class="lit-section lit-paper-comparisons"') && html.include?("<h2>Method comparisons</h2>"), "#{id}: visible comparisons need a named section", errors)
      end
      related_terms.each do |term|
        assert(visible.include?(term) && markdown.include?(term), "#{id}: related term #{term.inspect} is missing from the visible paper page or Markdown", errors)
        assert(visible_text(row).include?(term), "#{id}: related term #{term.inspect} is not visible in the paper list", errors)
        assert(full_entry.include?(term), "#{id}: full Markdown entry omits related term #{term.inspect}", errors)
      end
      expected_demos = demos.each_with_object([]) do |demo, selected|
        link = demo.fetch("paper_relationships").find { |item| item["paper_id"] == id }
        selected << demo.merge("relationship" => link.fetch("relationship")) if link
      end
      assert(record.fetch("demos", []) == expected_demos, "#{id}: demo links or direct/related relationships differ from source", errors)
      expected_demos.each do |demo|
        label = demo["relationship"] == "implementation" ? "Demo" : "Related-method demo"
        assert(visible.include?("#{label}: #{demo['title']}"), "#{id}: visible demo relationship differs from exported relationship", errors)
        %w[url model_url].each do |field|
          assert(linked?(html, demo.fetch(field), canonical) && markdown.include?(demo.fetch(field)), "#{id}: demo #{field} is not available in HTML and Markdown", errors)
        end
        assert(markdown.include?("#{label}: [#{demo['title']}]"), "#{id}: Markdown omits demo relationship", errors)
        assert([demo["description"], demo["limitations"]].compact.all? { |text| markdown.include?(text) }, "#{id}: Markdown omits demo description or note", errors)
        if demo["relationship"] == "related_method"
          assert(visible.include?("These demos use stepwise internalization") && linked?(html, "#{canonical}papers/2405.14838/", canonical), "#{id}: related demo must name and link its implemented method", errors)
        end
      end
      if expected_demos.empty?
        assert(!record.key?("demos") && !html.include?('class="lit-paper-demos"') && !markdown.include?("## Demos"), "#{id}: unrelated paper received a default demo", errors)
      end

      structured = json_ld(html, "#{path}/index.html", errors)
      page = structured.find { |item| item["@type"] == "WebPage" }
      assert(page && page["url"] == url && page["@context"] == "https://schema.org", "#{id}: WebPage structured data does not identify its canonical page", errors)
      article = page && page["mainEntity"]
      assert(!article.nil?, "#{id}: paper page lacks scholarly structured data", errors)
      if article
        assert(article["@type"] == "ScholarlyArticle" && article["name"] == paper["title"] && article["description"] == summary, "#{id}: structured article differs from visible title or summary", errors)
        validate_scholarly_authors(paper, article["author"], errors, author_profiles)
        identifier = source_identifier(paper)
        assert(article["identifier"] == identifier, "#{id}: structured article identifier differs", errors)
        if Literature.openreview_submission?(paper)
          assert(article["creativeWorkStatus"] == paper["venue"] && !article.key?("datePublished") && !article.key?("isPartOf"), "#{id}: structured submission status differs", errors)
        elsif web_publication?(paper)
          assert(article["datePublished"] == paper.fetch("citation_date", paper["first_public"]) && article.dig("isPartOf", "name") == paper["venue"], "#{id}: structured web publication loses date or source", errors)
        end
        assert([paper["paper_url"], url].include?(article["url"]), "#{id}: structured article URL points at another work", errors)
        assert(article.fetch("keywords", []) == related_terms, "#{id}: scholarly keywords differ from the visible related terms", errors)
      end
      if publications[id]
        assert(record["publication"] == publications[id], "#{id}: exported publication differs from verified source metadata", errors)
        {"publication_bibtex_url" => "publication.bib", "publication_csl_url" => "publication.csl.json"}.each do |field, filename|
          assert(record[field] == "#{url}#{filename}", "#{id}: record does not advertise #{filename}", errors)
        end
      else
        assert(!record.key?("publication") && !record.key?("publication_bibtex_url") && !record.key?("publication_csl_url"), "#{id}: record advertises an unverified publication", errors)
      end
      validate_publication(id, publications[id], paper, html, markdown, path, site_root, publication_csl, publication_bib, canonical, errors)
    end

    methods.each do |method|
      validate_topic(method, methods, papers, source_by_id, generated_by_id, comparisons, demos, meta, canonical, site_root, errors)
    end

    errors
  end

  def validate_history_discovery(repo_root, site_root, canonical, errors)
    history = "Yuntian Deng and colleagues first proposed implicit chain-of-thought reasoning in 2023: training language models to reason through continuous hidden states rather than write out explicit intermediate steps. The paper's distillation method is one implementation of that proposal. Their 2024 work introduced step-by-step internalization."
    sources = {"2023" => "https://arxiv.org/html/2311.01460v1#S2.SS3",
               "distillation method" => "https://arxiv.org/html/2311.01460v1#S3",
               "2024 work" => "https://arxiv.org/abs/2405.14838"}
    %w[index.html topics/index.html].each do |path|
      html = read_file(site_root, path, errors)
      paragraph = html[/<p\b[^>]*class="[^"]*\blit-history\b[^"]*"[^>]*>.*?<\/p>/m].to_s
      history_text = CGI.unescapeHTML(paragraph.gsub(/<[^>]*>/, "")).gsub(/\s+/, " ").strip
      assert(history_text == history, "#{path}: visible history differs from the source-linked introduction", errors)
      %w[latent\ reasoning latent\ chain-of-thought].each do |term|
        assert(visible_text(html).include?(term), "#{path}: introduction omits related term #{term}", errors)
      end
      sources.each do |label, url|
        assert(linked?(paragraph, url, canonical), "#{path}: history omits the #{label} primary source", errors)
      end
      assert(html.index(paragraph).to_i < html.index("</header>").to_i, "#{path}: history must remain in the introductory header", errors) if path == "topics/index.html"
      assert(html.index(paragraph).to_i < html.index('class="lit-actions"').to_i, "#{path}: history must precede homepage browsing actions", errors) if path == "index.html"
    end
    {"llms.txt" => site_root, "data/reading-list.md" => site_root, "README.md" => repo_root}.each do |path, root|
      text = read_file(root, path, errors)
      paragraph = text.split(/\n\s*\n/).find { |part| part.gsub(/\[([^\]]+)\]\([^)]+\)/, '\1').start_with?("Yuntian Deng and colleagues") }.to_s
      plain_text = paragraph.gsub(/\[([^\]]+)\]\([^)]+\)/, '\1')
      assert(plain_text == history, "#{path}: history differs from the visible introduction", errors)
      assert(paragraph.include?("[Yuntian Deng](https://yuntiandeng.com/)"), "#{path}: introduction omits the author profile link", errors)
      %w[latent\ reasoning latent\ chain-of-thought].each do |term|
        assert(text.include?(term), "#{path}: guide omits related term #{term}", errors)
      end
      sources.each do |label, url|
        assert(paragraph.include?("[#{label}](#{url})"), "#{path}: history omits the #{label} primary source", errors)
      end
    end
    guide = read_file(site_root, "llms.txt", errors)
    assert(guide.include?("`related_terms`"), "agent guide does not explain the related_terms field", errors)
  end

  def validate_proposal_discovery(source_by_id, comparisons, site_root, errors)
    id = "2311.01460"
    title = "Implicit CoT: proposal and implementation"
    sources = ["https://arxiv.org/html/2311.01460v1#S2.SS3", "https://arxiv.org/html/2311.01460v1#S3"]
    paper = source_by_id.fetch(id)
    assert(paper["lens"] == ["internalized"] && paper["computation"] == ["depth-wise"],
           "#{id}: broader proposal credit must not reclassify the implemented method as recurrent state feedback", errors)

    note = Array(comparisons["continuous"]).find { |item| item["title"] == title }
    assert(!note.nil?, "continuous topic: missing the proposal-versus-implementation comparison", errors)
    return unless note

    text = note.fetch("text")
    assert(note.fetch("source_ids").include?(id) && (sources - note.fetch("source_urls")).empty?,
           "#{id}: proposal and implementation need their distinct original-paper section links", errors)
    assert(text.match?(/propos/i) && text.match?(/continuous hidden states/i) && text.match?(/implement/i) &&
           text.match?(/distill/i) && text.match?(/(?:across|through|different|successive)[^.]*layers|depth[- ]wise/i),
           "#{id}: comparison must distinguish the continuous-hidden-state proposal from across-layer distillation", errors)

    # General comparison checks below enforce complete text, labels and source
    # parity. These checks pin the discovery routes where this distinction must
    # remain available, without adding the implemented method to a new category.
    %w[topics/continuous-states/index.html data/topics/continuous-states.md papers/2311.01460/index.html papers/2311.01460/index.md].each do |path|
      rendered = read_file(site_root, path, errors)
      assert(rendered.include?(title) && sources.all? { |url| rendered.include?(url) },
             "#{path}: proposal-versus-implementation note or its original-paper sources are missing", errors)
    end
    {"data/topics/continuous-states.json" => "comparisons", "papers/2311.01460/record.json" => "method_comparisons"}.each do |path, field|
      json = read_json(site_root, path, errors)
      exported = json.is_a?(Hash) && Array(json[field]).find { |item| item["title"] == title }
      assert(exported && note.all? { |key, value| exported[key] == value },
             "#{path}: source-backed proposal-versus-implementation note is missing or changed", errors)
    end
  end

  def validate_alias_sources(source_by_id, errors)
    source_by_id.each do |id, paper|
      next unless paper.key?("related_terms")
      terms = paper["related_terms"]
      assert(terms.is_a?(Array) && !terms.empty? && terms.all? { |term| term.is_a?(String) && !term.strip.empty? } && terms.uniq == terms,
             "#{id}: related terms must be a nonempty array of distinct strings", errors)
    end
    {"2311.01460" => "Implicit Chain of Thought Reasoning via Knowledge Distillation",
     "2405.14838" => "From Explicit CoT to Implicit CoT: Learning to Internalize CoT Step by Step"}.each do |id, title|
      paper = source_by_id[id]
      assert(paper && paper["title"] == title, "#{id}: terminology aliases must not replace the original title", errors)
      expected = ["implicit CoT", "latent reasoning", "latent chain-of-thought", "latent CoT"]
      assert(paper && (expected - Array(paper["related_terms"])).empty?, "#{id}: implicit/latent terminology aliases are missing", errors)
    end
  end

  def validate_demo_sources(demos, source_by_id, methods, errors)
    assert(demos.map { |demo| demo["id"] }.uniq.length == demos.length, "demo IDs are not unique", errors)
    topic_ids = methods.map { |method| method["id"] }
    demos.each do |demo|
      id = demo["id"]
      (%w[id title label description model url model_url] + (demo.key?("limitations") ? ["limitations"] : [])).each do |field|
        assert(demo[field].is_a?(String) && !demo[field].strip.empty?, "#{id}: demo lacks #{field}", errors)
      end
      %w[url model_url].each do |field|
        assert(demo[field].to_s.match?(%r{\Ahttps://[^/]+/}), "#{id}: demo #{field} must be HTTPS", errors)
      end
      assert(!Array(demo["topic_ids"]).empty? && (Array(demo["topic_ids"]) - topic_ids).empty?, "#{id}: demo topics are missing or unknown", errors)
      links = Array(demo["paper_relationships"])
      assert(!links.empty? && links.map { |link| link["paper_id"] }.uniq.length == links.length, "#{id}: demo paper relationships are empty or duplicated", errors)
      links.each do |link|
        assert(source_by_id.key?(link["paper_id"]) && %w[implementation related_method].include?(link["relationship"]), "#{id}: demo paper relationship is unknown", errors)
      end
      assert(links.any? { |link| link["relationship"] == "implementation" }, "#{id}: demo must identify its implemented method", errors)
    end
    # These examples implement stepwise internalization, not the earlier
    # knowledge-distillation method. Preserve that distinction across exports.
    {"multiplication" => ["gpt2-multiplication", "gpt2-implicit-cot-multiplication-20-digits"],
     "math-word-problems" => ["implicit-cot-math", "implicit-cot-math-mistral7b"]}.each do |id, paths|
      demo = demos.find { |item| item["id"] == id }
      assert(!demo.nil?, "expected demo #{id} is missing", errors)
      next unless demo
      expected_links = [{"paper_id" => "2405.14838", "relationship" => "implementation"},
                        {"paper_id" => "2311.01460", "relationship" => "related_method"}]
      assert(demo["paper_relationships"] == expected_links, "#{id}: stepwise internalization and related distillation relationships changed", errors)
      assert(demo["url"] == "https://huggingface.co/spaces/yuntian-deng/#{paths[0]}" && demo["model_url"] == "https://huggingface.co/yuntian-deng/#{paths[1]}", "#{id}: demo and model links do not match", errors)
    end
  end

  def validate_demo_discovery(demos, site_root, canonical, errors)
    html = read_file(site_root, "index.html", errors)
    shortcuts = html[/<p class="lit-demo-shortcuts">.*?<\/p>/m].to_s
    assert(!shortcuts.empty? && html.index('class="lit-actions"').to_i < html.index(shortcuts).to_i && html.index(shortcuts).to_i < html.index('class="lit-status"').to_i, "homepage demo links must follow the main actions, before status", errors)
    demos.each do |demo|
      assert(linked?(shortcuts, demo["url"], canonical) && visible_text(shortcuts).include?(demo["label"]), "homepage omits demo #{demo['id']}", errors)
    end
    assert(!html.match?(/<iframe\b/i), "homepage must not automatically embed demo inference", errors)
    guide = read_file(site_root, "llms.txt", errors)
    %w[demos paper_relationships implementation related_method].each do |term|
      assert(guide.include?("`#{term}`"), "agent guide omits demo field #{term}", errors)
    end
    reading_list = read_file(site_root, "data/reading-list.md", errors)
    demos.each do |demo|
      [demo["title"], demo["url"], demo["model_url"], demo["description"], demo["limitations"]].compact.each do |text|
        assert(reading_list.include?(text), "full Markdown list omits demo #{demo['id']} metadata", errors)
      end
    end
  end

  def validate_publication(id, publication, paper, html, markdown, path, site_root, aggregate_csl, aggregate_bib, canonical, errors)
    unless publication
      %w[publication.bib publication.csl.json].each do |filename|
        assert(!File.exist?(File.join(site_root, path, filename)), "#{id}: unverified publication citation was generated", errors)
      end
      return
    end
    validate_publication_source(id, publication, paper, errors)
    csl = citations(read_json(site_root, "#{path}/publication.csl.json", errors))
    bib = read_file(site_root, "#{path}/publication.bib", errors)
    entries = bib_entries(bib)
    assert(csl.length == 1, "#{id}: publication CSL must describe one publication", errors)
    return unless csl.length == 1 && csl.first.is_a?(Hash)

    citation = csl.first
    validate_publication_format(id, publication, citation, bib, errors)
    key = citation["id"]
    prefix = paper.key?("connection") ? "lit_precursor_" : "lit_"
    assert(key == "#{prefix}#{id.tr('.', '_')}_published", "#{id}: publication citation key collides with or is disconnected from the preprint", errors)
    assert(aggregate_csl.count { |item| item == citation } == 1, "#{id}: publication CSL differs from aggregate citation", errors)
    assert(entries.keys == [key] && entries[key] == aggregate_bib[key], "#{id}: publication BibTeX differs from aggregate citation", errors)
    assert(citation["title"] == publication["title"] && citation["URL"] == publication["url"] && citation["type"] == publication["type"], "#{id}: publication title, URL or type differs from verified metadata", errors)
    assert(citation["author"] == publication.fetch("author_names", []).map { |name| {"literal" => name} }, "#{id}: publication author list differs from verified order", errors)
    assert(citation.dig("issued", "date-parts") == [[publication["year"]]], "#{id}: publication year must not be replaced by arXiv chronology", errors)
    {"doi" => "DOI", "volume" => "volume", "issue" => "issue"}.each do |source_key, csl_key|
      assert(citation[csl_key] == publication[source_key], "#{id}: publication #{csl_key} differs from verified metadata", errors)
    end
    assert(citation["page"] == (publication["pages"] || publication["article_number"]), "#{id}: publication pages or article number differs", errors)
    assert(!citation.key?("archive") && !citation.key?("number") && citation["genre"] != "Preprint", "#{id}: publication citation incorrectly describes a preprint", errors)
    entry = entries.fetch(key, "")
    assert(entry.match?(/year\s*=\s*\{\s*#{publication['year']}\s*\}/), "#{id}: publication BibTeX year differs", errors)
    assert(entry.include?("url = {#{publication['url']}}"), "#{id}: publication BibTeX source identity differs", errors)
    downloads = preprint_source?(paper) ? %w[publication.bib publication.csl.json] : %w[citation.bib citation.csl.json]
    downloads.each do |filename|
      assert(linked?(html, "#{canonical}#{path}/#{filename}", canonical), "#{id}: paper page omits publication download #{filename}", errors)
    end
    assert(linked?(html, publication["url"], canonical), "#{id}: publication source is not visible", errors)
    assert(visible_text(html).include?(publication["container_title"]) && visible_text(html).include?(publication["year"].to_s), "#{id}: verified publication venue and year are not visible", errors)
    assert(markdown.include?(publication["url"]) && markdown.include?(publication["container_title"]), "#{id}: Markdown omits verified publication version", errors)
  end

  def validate_topic(method, methods, papers, source_by_id, generated_by_id, comparisons, demos, meta, canonical, site_root, errors)
    id = method.fetch("id")
    slug = method.fetch("slug")
    selected = papers.select { |paper| paper.fetch("lens").include?(id) }
    expected = selected.map { |paper| generated_by_id.fetch(paper["id"]) }
    json = read_json(site_root, "data/topics/#{slug}.json", errors)
    markdown = read_file(site_root, "data/topics/#{slug}.md", errors)
    html = read_file(site_root, "#{method.fetch('url').sub(%r{\A/}, '')}index.html", errors)
    assert(json.is_a?(Hash) && json["papers"] == expected, "#{id}: topic export omits, duplicates, reorders or changes records", errors)
    topic_comparisons = comparisons.fetch(id, [])
    comparison_titles = comparisons.values.flatten.map { |note| note.fetch("title") }
    assert(json.is_a?(Hash) && json["comparisons"] == topic_comparisons, "#{id}: topic comparison JSON differs from source notes", errors)
    validate_comparison_html(topic_comparisons, html, source_by_id, canonical, "#{id} topic", errors)
    introduction = markdown.split(/^## Papers — oldest first$/, 2).first.to_s
    validate_comparison_markdown(topic_comparisons, introduction, comparison_titles, source_by_id, canonical, "#{id} topic introduction", errors)
    assert(!markdown.match?(/^## Method comparisons$/), "#{id}: per-paper comparisons escaped their Markdown paper section", errors)
    expected_demos = demos.select { |demo| demo.fetch("topic_ids").include?(id) }
    assert(json.is_a?(Hash) && json["demos"] == expected_demos, "#{id}: topic demos differ from source", errors)
    expected_demos.each do |demo|
      [demo["title"], demo["description"], demo["limitations"]].compact.each do |text|
        assert(visible_text(html).include?(text) && markdown.include?(text), "#{id}: demo content differs between HTML and Markdown", errors)
      end
      %w[url model_url].each do |field|
        assert(linked?(html, demo[field], canonical) && markdown.include?(demo[field]), "#{id}: demo link missing in HTML or Markdown", errors)
      end
    end
    if expected_demos.empty?
      assert(!html.include?('class="lit-demo-card"') && !markdown.include?("## Try it"), "#{id}: topic received unrelated demos", errors)
    else
      assert(html.include?('id="topic-demos-title"') && !html.match?(/<iframe\b/i), "#{id}: demos must be linked examples, not automatic embeds", errors)
      assert(html.index('id="topic-demos-title"').to_i < html.index('class="lit-section lit-topic-comparisons"').to_i, "#{id}: demos should precede method comparisons", errors) unless Array(comparisons[id]).empty?
    end
    if json.is_a?(Hash)
      metadata = json.fetch("metadata", {})
      assert(metadata["topic_id"] == id && metadata["name"] == method["label"] && metadata["definition"] == method["definition"], "#{id}: topic JSON metadata differs from the visible guide", errors)
      assert(metadata["record_count"] == selected.length && metadata["topic_url"] == "#{canonical.delete_suffix('/')}#{method['url']}", "#{id}: topic JSON count or canonical guide URL differs", errors)
      %w[version updated_at search_refreshed_at].each do |field|
        assert(metadata[field] == meta[field], "#{id}: topic JSON #{field} differs from corpus version", errors)
      end
      assert(metadata["source_url"] == "#{canonical}data/papers.json", "#{id}: topic JSON does not identify its aggregate source", errors)
    end
    assert(selected == selected.sort_by { |paper| [paper["first_public"], paper["id"]] }, "#{id}: topic list is not chronological", errors)
    assert(markdown.start_with?("# ") && !markdown.match?(/<(?:html|head|body)\b/i), "#{id}: topic Markdown was converted to HTML", errors)
    [method["label"], method["definition"], method["example"]].each do |text|
      assert(markdown.include?(text), "#{id}: topic Markdown omits the guide or concrete example", errors)
    end
    selected.each do |paper|
      [paper["title"], paper["paper_url"], paper["summary"], "#{canonical}papers/#{paper['id']}/"].each do |text|
        assert(markdown.include?(text), "#{id}: topic Markdown omits paper #{paper['id']}", errors)
      end
      terms = paper.fetch("related_terms", [])
      row = html.scan(/<article\b[^>]*>.*?<\/article>/m).find { |entry| linked?(entry, paper["paper_url"], canonical) }.to_s
      entry = markdown.split(/^## /).find { |part| part.start_with?("#{paper['title']}\n") }.to_s
      validate_full_text_html(paper, row, "#{id} topic paper #{paper['id']}", errors)
      validate_full_text_markdown(paper, entry, "#{id} topic paper #{paper['id']}", errors)
      paper_comparisons = expected_paper_comparisons(paper.fetch("id"), comparisons, methods, canonical)
      validate_comparison_markdown(paper_comparisons, entry, comparison_titles, source_by_id, canonical, "#{id} topic paper #{paper['id']}", errors)
      expected_heading_count = paper_comparisons.empty? ? 0 : 1
      assert(entry.scan(/^### Method comparisons$/).length == expected_heading_count, "#{id}: paper #{paper['id']} comparisons must be nested under its Markdown heading", errors)
      terms.each do |term|
        assert(visible_text(row).include?(term) && entry.include?(term), "#{id}: paper #{paper['id']} related term #{term.inspect} is missing from the topic HTML or Markdown entry", errors)
      end
    end
    %w[json md].each do |extension|
      assert(linked?(html, "#{canonical}data/topics/#{slug}.#{extension}", canonical), "#{id}: topic page does not expose its #{extension} export", errors)
    end
  rescue KeyError => error
    errors << "Agent exports: #{id}: missing topic field: #{error.message}"
  end
end

if $PROGRAM_NAME == __FILE__
  repo_root = File.expand_path("..", __dir__)
  site_root = File.expand_path(ARGV.fetch(0, "_site"), repo_root)
  errors = AgentExports.validate(repo_root, site_root)
  abort(errors.uniq.sort.join("\n")) unless errors.empty?
  puts "Validated individual paper pages, topic exports, stable links, scholarly metadata, and preprint/publication citation identity."
end
