# frozen_string_literal: true

module Jobs
  # Sets the topics already imported from a feed to the language chosen for it on the Display names page.
  class RssOneboxApplyLanguage < ::Jobs::Base
    cluster_concurrency 1

    def execute(args)
      feed_id = args[:feed_id].to_s
      language = ::DiscourseRssOnebox.language(feed_id)
      return if language.blank? || !SiteSetting.content_localization_enabled

      PostCustomField.where(name: ::DiscourseRssOnebox::FEED_ID_FIELD, value: feed_id).order(:post_id).pluck(:post_id).each do |post_id|
        # A language saved while this runs has queued a job of its own.
        break if ::DiscourseRssOnebox.language(feed_id) != language
        post = Post.find_by(id: post_id)
        next unless post&.topic && ::DiscourseRssOnebox.configured?(post.topic.category_id)
        ::DiscourseRssOnebox::Translator.assign_language!(post, language)
      end
    end
  end
end
