# frozen_string_literal: true

module ::DiscourseRssOnebox
  TRANSLATIONS_FIELD = "rss_onebox_translations"

  # Translates what the preview of an imported post shows, for each language Discourse keeps a translated copy in. The heading is the topic's translated title without its source prefix. The text (the preview's description or the video description) is translated once per language with Discourse AI's post translator and stored on the post, so rendering a copy never calls the model.
  module Translator
    def self.enabled?
      SiteSetting.rss_onebox_translate_previews && SiteSetting.content_localization_enabled
    end

    # Discourse AI is optional: without it, or with its translation turned off, headings are still translated wherever the topic has a translated title.
    def self.model_available?
      defined?(::DiscourseAi::Translation) && ::DiscourseAi::Translation.enabled? &&
        ::DiscourseAi::Translation.credits_available_for_post_localization?
    end

    # The text to translate, read from the rendered original because most descriptions come from the article page and are stored nowhere else. Video descriptions are taken from the stored field, which keeps their line breaks.
    def self.source_text(post)
      doc = Renderer.with_feed_data(post.cooked, post)
      return post.custom_fields[VIDEO_FIELD].presence if doc.at_css(".rss-onebox-description")
      Renderer.text_node(doc)&.text&.squish.presence
    end

    def self.fingerprint(text)
      Digest::SHA1.hexdigest(text)
    end

    def self.stored(post, locale)
      return nil if !enabled?
      post.custom_fields[TRANSLATIONS_FIELD]&.dig(locale, "text").presence
    end

    # The languages whose stored text is missing or was made from another source text.
    def self.pending_locales(post, source = source_text(post))
      return [] if source.blank?
      saved = post.custom_fields[TRANSLATIONS_FIELD] || {}
      sha = fingerprint(source)
      copy_locales(post).reject { |locale| saved.dig(locale, "source") == sha }
    end

    def self.copy_locales(post)
      post.localizations.select { |l| Renderer.link_only?(post, l) }.map(&:locale)
    end

    # Translates and stores the text for every pending language. A failed language is left pending, so the next refresh tries it again.
    def self.translate!(post)
      return if !enabled?
      source = source_text(post)
      pending = pending_locales(post, source)
      return if pending.empty? || !model_available?

      saved = (post.custom_fields[TRANSLATIONS_FIELD] || {}).deep_dup
      sha = fingerprint(source)
      pending.each do |locale|
        text = request(source, locale, post)
        next if text.blank?
        saved[locale] = { "source" => sha, "text" => text }
        # Only this field is written, because other fields may have changed during the request.
        post.upsert_custom_fields(TRANSLATIONS_FIELD => saved.to_json)
        post.custom_fields[TRANSLATIONS_FIELD] = saved
      end
    end

    def self.request(text, locale, post)
      ::DiscourseAi::Translation::PostRawTranslator.new(text: text, target_locale: locale, post: post).translate.to_s.strip
    rescue StandardError => e
      Rails.logger.warn("#{PLUGIN_NAME}: translating the preview of post #{post.id} to #{locale} failed: #{e.class} - #{e.message}")
      nil
    end

    # Sets a post and its topic to the given language, removes the machine translation into that language, which the original is already in, and requests the missing ones. Translations by people are kept. Only records that already have translations, or that Discourse's backfill covers, are completed, so that saving a feed's language does not translate a history the forum leaves out.
    def self.assign_language!(post, language)
      [[post, :PostLocalizer], [post.topic, :TopicLocalizer]].each do |record, localizer|
        complete = record.localizations.any? || in_backfill?(post)
        if !LocaleNormalizer.is_same?(record.locale, language)
          record.update_column(:locale, language)
          record.localizations.each do |l|
            next if !LocaleNormalizer.is_same?(l.locale, language) || !by_machine?(l)
            l.destroy! if record == post.topic || Renderer.link_only?(post, l)
          end
        end
        create_missing(record, localizer) if complete && translatable?(post)
      end
    end

    def self.by_machine?(localization)
      localization.localizer_user_id == Discourse::SYSTEM_USER_ID
    end

    def self.in_backfill?(post)
      return false if !model_available? || !::DiscourseAi::Translation.backfill_enabled?
      start = ::DiscourseAi::Translation.backfill_start_at
      start.present? && post.created_at >= start
    end

    # Discourse's own rule for which posts it translates, by author, category and message type. It exists since 2026.10; before that, missing translations are left to Discourse's backfill.
    def self.translatable?(post)
      model_available? && ::DiscourseAi::Translation.respond_to?(:post_translatable?) &&
        ::DiscourseAi::Translation.post_translatable?(post)
    end

    def self.create_missing(record, localizer)
      existing = record.localizations.reload.map(&:locale)
      ::DiscourseAi::Translation.locales.each do |locale|
        next if [record.locale, *existing].any? { |l| LocaleNormalizer.is_same?(l, locale) }
        ::DiscourseAi::Translation.const_get(localizer).localize(record, locale)
      rescue StandardError => e
        Rails.logger.warn("#{PLUGIN_NAME}: translating #{record.class.name.downcase} #{record.id} to #{locale} failed: #{e.class} - #{e.message}")
      end
    end

    # The topic's title in the copy's language, without the part the title format puts in front of it, or nil when the topic has no title in that language. The model translates that part along with the title ("blog :" in French), so it is recognised by its colons and the source name in it. The whole title is used when the original title has no such part, or when the translation has fewer colons than the original and has therefore lost it.
    def self.heading(post, locale)
      return nil if !enabled?
      topic = post.topic
      title = topic.get_localization(locale, fallback: false)&.title
      return nil if title.blank?

      fields = post.custom_fields
      source = ::DiscourseRssOnebox.resolve_source(fields[FEED_ID_FIELD], fields[SOURCE_FIELD])
      format = ::DiscourseRssOnebox.title_format(youtube: ::DiscourseRssOnebox.youtube_url?(post.raw.strip))
      prefix = format[/\A(.*%\{source\}.*:)\s*%\{title\}\z/, 1]
      return title if prefix.nil? || source.blank?

      prefix = prefix.sub("%{source}") { source }
      return title if !topic.title.start_with?(prefix) || title.count(":：") < topic.title.count(":")

      colons = prefix.count(":")
      match = title.match(/\A((?:[^:：]*[:：]){#{colons}})\s*(.+)\z/m)
      match && match[1].downcase.include?(source.downcase) ? match[2] : title
    end
  end
end
