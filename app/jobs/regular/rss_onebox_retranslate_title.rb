# frozen_string_literal: true

module Jobs
  # Translates a silently renamed topic's title again, in the languages it already has a machine translation in, within Discourse AI's daily limit for repeated translations of one topic.
  class RssOneboxRetranslateTitle < ::Jobs::Base
    cluster_concurrency 1

    def execute(args)
      translator = ::DiscourseRssOnebox::Translator
      return unless translator.enabled? && translator.model_available?
      topic = Topic.find_by(id: args[:topic_id])
      return unless topic && ::DiscourseRssOnebox.configured?(topic.category_id)

      localizer = ::DiscourseAi::Translation::TopicLocalizer
      topic.localizations.select { |l| translator.by_machine?(l) }.map(&:locale).each do |locale|
        localizer.localize(topic, locale) if localizer.has_relocalize_quota?(topic, locale)
      rescue StandardError => e
        Rails.logger.warn("#{::DiscourseRssOnebox::PLUGIN_NAME}: translating the title of topic #{topic.id} to #{locale} failed: #{e.class} - #{e.message}")
      end
    end
  end
end
