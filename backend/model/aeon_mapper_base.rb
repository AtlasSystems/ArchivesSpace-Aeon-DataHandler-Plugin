require_relative "aeon_predefined_extractors"
require_relative "aeon_mapping_engine"

class AeonMapperBase

  # Truthy values accepted by the boolean-ish query parameters on the customer
  # endpoints. The AS Endpoint DSL has no boolean param type, so flags arrive
  # as strings.
  TRUTHY_PARAM_VALUES = %w[true 1 yes].freeze

  def self.truthy_param?(value)
    TRUTHY_PARAM_VALUES.include?(value.to_s.downcase)
  end

  # Main entry point: map a record to the Aeon response format.
  # opts:
  #   :include_digital_objects — keep digital-object instances in the
  #     instances array (default false; container instances only)
  #   :consumer_id — resolved numeric id of the consumer whose rule partition
  #     to use (see AeonConsumer). The endpoint layer resolves the consumer
  #     key to this id.
  def self.map(record_json, repo_id, record_type, opts = {})
    # IMPORTANT: the mapping engine looks rules up by the numeric ArchivesSpace
    # repository id (aeon_field_mappings.repo_id). The CRUD/list/preview/export
    # endpoints all store and query rules by that numeric id, so the engine
    # MUST be called with repo_id — not the repo_code. (repo_code is only used
    # for repo_settings_for, since the per-repo system settings in AppConfig
    # ARE keyed by repo_code.)
    repo_code   = extract_repo_code(record_json, repo_id)
    consumer_id = opts[:consumer_id]

    # Build flat Aeon fields via engine (keyed by numeric repo_id)
    fields = AeonMappingEngine.build_aeon_fields(record_json, consumer_id, repo_id, record_type)

    # System information always merged (not configurable via mapping rules)
    repo_settings = repo_settings_for(repo_code)
    system_info = extract_system_information(record_json, repo_settings)
    fields.merge!(system_info)

    # Extract instances (flat, engine-mapped — also keyed by numeric repo_id)
    instances = extract_instances(record_json, repo_id,
                                  include_digital_objects: opts.fetch(:include_digital_objects, false),
                                  consumer_id: consumer_id,
                                  include_kinds: opts.fetch(:include_instance_kinds, false))

    {
      "record_type" => record_type,
      "record_uri"  => record_json["uri"],
      "fields"      => fields,
      "instances"   => instances
    }
  end

  # --- System Information ---

  def self.extract_system_information(record_json, repo_settings)
    fields = {}

    fields["SystemID"] = if repo_settings[:aeon_external_system_id] && !repo_settings[:aeon_external_system_id].to_s.empty?
                           repo_settings[:aeon_external_system_id]
                         else
                           "ArchivesSpace"
                         end

    public_proxy = AppConfig.has_key?(:public_proxy_url) ? AppConfig[:public_proxy_url] : nil
    public_url   = AppConfig.has_key?(:public_url) ? AppConfig[:public_url] : nil
    return_url   = public_proxy || public_url || ""
    fields["ReturnLinkURL"] = "#{return_url}#{record_json["uri"]}"

    fields["ReturnLinkSystemName"] = if repo_settings[:aeon_return_link_label] && !repo_settings[:aeon_return_link_label].to_s.empty?
                                       repo_settings[:aeon_return_link_label]
                                     else
                                       "ArchivesSpace"
                                     end

    fields["Site"] = repo_settings[:aeon_site_code] if repo_settings[:aeon_site_code]

    # Stock column guards — Aeon's SetFieldValue raises on over-long values.
    # (Transactions.SystemID is nvarchar(100), Transactions.Site nvarchar(20).)
    fields["SystemID"] = fields["SystemID"][0, 100] if fields["SystemID"].is_a?(String)
    fields["Site"]     = fields["Site"][0, 20]      if fields["Site"].is_a?(String)

    fields
  end

  # --- Instances / Containers ---

  # repo_id is the numeric ArchivesSpace repository id — the engine looks up
  # instance rules by that id (see note in .map). consumer_id selects the
  # consumer partition whose "instance" rules apply.
  # Digital-object instances are excluded unless include_digital_objects is
  # set — consumers opt in via the include_digital_objects query parameter.
  # include_kinds wraps each row as { "instance_kind" => "digital_object" or
  # "container", "fields" => {...} } — the subtree endpoints need the marker
  # independent of rule configuration (the rule-driven digital-object fields
  # ship disabled by default).
  def self.extract_instances(record_json, repo_id, include_digital_objects: false,
                             consumer_id: nil, include_kinds: false)
    # Enrich each instance and run through engine
    enriched_instances(record_json, include_digital_objects: include_digital_objects).map do |instance, enriched|
      result = AeonMappingEngine.build_aeon_fields(enriched, consumer_id, repo_id, "instance")
      next nil if result.empty?
      next result unless include_kinds

      {
        "instance_kind" => instance["digital_object"] ? "digital_object" : "container",
        "fields"        => result
      }
    end.compact
  rescue => e
    Log.warn("AeonDataHandler: Error extracting instances: #{e.message}")
    []
  end

  # Pairs each instance of a record with its enriched copy (location columns
  # injected as _location) — the JSON the "instance" rules evaluate against.
  def self.enriched_instances(record_json, include_digital_objects: false)
    instances_data = record_json["instances"] || []
    instances_data = instances_data.reject { |i| i["digital_object"] } unless include_digital_objects
    return [] if instances_data.empty?

    # Batch load locations
    location_refs = instances_data.map do |instance|
      tc = instance.dig("sub_container", "top_container", "_resolved")
      next unless tc
      locations = tc["container_locations"] || []
      next if locations.empty?
      most_recent = locations.sort_by { |l| l["start_date"] || "" }.last
      most_recent && most_recent["ref"] ? most_recent["ref"] : nil
    end.compact

    locations_map = batch_load_locations(location_refs)

    instances_data.map { |instance| [instance, enrich_instance(instance, locations_map)] }
  end

  # Staff-UI preview of the "instance" rules: one trace per instance of the
  # record, digital-object instances included. Each trace carries what the
  # predefined extractors read from that instance and what the given rules
  # produce for it. Unlike extract_instances, an instance with no mapped
  # output still gets a trace, so the preview shows why a rule came out empty.
  def self.instance_previews(record_json, rules)
    enriched_instances(record_json, include_digital_objects: true).map do |instance, enriched|
      extracted_values = AeonPredefinedExtractors.extract_all("instance", enriched)
      {
        "instance_kind"    => instance["digital_object"] ? "digital_object" : "container",
        "label"            => instance_preview_label(extracted_values),
        "extracted_values" => extracted_values,
        "mapped_output"    => AeonMappingEngine.evaluate_rules(rules, enriched, "instance")
      }
    end
  end

  # The staff-UI preview traces for one record. The "instance" rules run once
  # per instance of the record, so they get one trace per instance (see
  # instance_previews). Every other record type gets one trace for the record
  # itself, without an instance_kind or a label.
  def self.preview_traces(record_type, record_json, rules)
    return instance_previews(record_json, rules) if record_type == "instance"

    [{
      "extracted_values" => AeonPredefinedExtractors.extract_all(record_type, record_json),
      "mapped_output"    => AeonMappingEngine.evaluate_rules(rules, record_json, record_type)
    }]
  end

  # A short name for one instance in the preview, for example "Box 1, Folder 3"
  # or a digital object's title. nil when the instance has neither.
  def self.instance_preview_label(extracted_values)
    container = extracted_values.values_at("top_container_label", "sub_container_label").compact.join(", ")
    return container unless container.empty?

    extracted_values["digital_object_title"]
  end

  # The record types whose instances the "instance" rules preview against.
  # The staff interface's Browse search keeps the same list in
  # AeonMappingController::PREVIEW_SEARCH_TYPES. Change both lists together.
  INSTANCE_PREVIEW_RECORD_TYPES = %w[archival_object resource accession].freeze

  # The record type a rule tab's preview loads for a URI of uri_type, or nil
  # when that tab cannot preview the record. Every tab previews its own record
  # type. The "instance" rules have no record of their own: they preview
  # against the instances of an archival object, a resource, or an accession.
  def self.preview_load_type(record_type, uri_type)
    accepted = record_type == "instance" ? INSTANCE_PREVIEW_RECORD_TYPES : [record_type]
    accepted.include?(uri_type) ? uri_type : nil
  end

  # The message the preview shows when preview_load_type returns nil: which
  # kind of record URI the rule tab needs.
  def self.preview_load_type_error(record_type)
    if record_type == "instance"
      return "To preview Instance / Container rules, enter the URI of an archival object, " \
             "a resource, or an accession."
    end

    label   = record_type.tr("_", " ")
    article = label.start_with?("a") ? "an" : "a"
    "To preview these rules, enter the URI of #{article} #{label}."
  end

  # Parses a record URI such as /repositories/2/archival_objects/5 into
  # { repo_id: 2, record_type: "archival_object", id: 5 }. record_type is nil
  # when the URI names something that is not a mappable record (a top
  # container, for example). Returns nil when the text is not a record URI.
  def self.parse_record_uri(record_uri)
    match = record_uri.to_s.match(%r{\A/repositories/(\d+)/([a-z_]+)/(\d+)\z})
    return nil unless match

    type = match[2].chomp("s")
    type = nil unless AeonFieldMapping::VALID_RECORD_TYPES.include?(type) && type != "instance"
    { repo_id: match[1].to_i, record_type: type, id: match[3].to_i }
  end

  def self.enrich_instance(instance, locations_map)
    # Deep-dup the instance so we don't mutate the original
    enriched = deep_dup(instance)

    tc = instance.dig("sub_container", "top_container", "_resolved")
    return enriched unless tc

    locations = tc["container_locations"] || []
    return enriched if locations.empty?

    most_recent = locations.sort_by { |l| l["start_date"] || "" }.last
    return enriched unless most_recent && most_recent["ref"]

    location = locations_map[most_recent["ref"]]
    if location
      enriched["_location"] = location.merge("ref" => most_recent["ref"])
    end

    enriched
  end

  # Batch load locations by URI reference.
  # In production, this uses the ArchivesSpace Location model.
  def self.batch_load_locations(location_refs)
    return {} if location_refs.empty?

    locations = {}
    location_refs.uniq.each do |ref|
      begin
        id_str = ref.to_s.split("/").last
        next unless id_str && id_str.match?(/\A\d+\z/)
        location_id = id_str.to_i
        next if location_id == 0
        location = Location[location_id]
        if location
          locations[ref] = {
            "title"                  => location.title,
            "building"               => location.building,
            "floor"                  => location.floor,
            "room"                   => location.room,
            "area"                   => location.area,
            "barcode"                => location.barcode,
            "classification"         => location.classification,
            "coordinate_1_label"     => location.coordinate_1_label,
            "coordinate_1_indicator" => location.coordinate_1_indicator,
            "coordinate_2_label"     => location.coordinate_2_label,
            "coordinate_2_indicator" => location.coordinate_2_indicator,
            "coordinate_3_label"     => location.coordinate_3_label,
            "coordinate_3_indicator" => location.coordinate_3_indicator
          }
        end
      rescue => e
        Log.warn("AeonDataHandler: Failed to load location #{ref}: #{e.message}")
      end
    end

    locations
  end

  def self.repo_settings_for(repo_code)
    settings = AppConfig.has_key?(:aeon_data_handler) ? AppConfig[:aeon_data_handler] : {}
    settings[repo_code.to_s.downcase] || {}
  end

  # --- Utility methods ---

  def self.strip_mixed_content(content)
    return nil unless content
    content.gsub(/<[^>]*>/, "").strip
  end

  def self.format_identifier(json)
    if json["id_0"]
      [json["id_0"], json["id_1"], json["id_2"], json["id_3"]]
        .compact.reject { |v| v.respond_to?(:empty?) && v.empty? }.join("-")
    else
      json["identifier"]
    end
  end

  def self.format_collection_id(resource_json)
    [resource_json["id_0"], resource_json["id_1"],
     resource_json["id_2"], resource_json["id_3"]]
      .compact
      .reject { |id| id.respond_to?(:empty?) && id.empty? }
      .join("-")
  end

  def self.resolved_resource_from(json)
    return nil unless json["resource"]
    if json["resource"].is_a?(Hash) && json["resource"]["_resolved"]
      return json["resource"]["_resolved"]
    end
    if json["_resolved_resource"]
      resource_ref = json["resource"].is_a?(Hash) ? json["resource"]["ref"] : json["resource"]
      resolved = json["_resolved_resource"]
      if resolved.is_a?(Hash) && resolved[resource_ref]
        entry = resolved[resource_ref]
        return entry.is_a?(Array) ? entry.first : entry
      elsif resolved.is_a?(Array)
        return resolved.first
      else
        return resolved
      end
    end
    nil
  end

  def self.extract_repo_code(json, repo_id)
    if json["repository"] && json["repository"]["_resolved"]
      json["repository"]["_resolved"]["repo_code"].to_s.downcase
    else
      repo_id.to_s
    end
  end

  def self.deep_dup(obj)
    case obj
    when Hash  then obj.transform_values { |v| deep_dup(v) }
    when Array then obj.map { |v| deep_dup(v) }
    else obj
    end
  end
end
