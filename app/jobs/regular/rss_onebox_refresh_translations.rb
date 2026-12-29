# frozen_string_literal: true

module Jobs
  # Translates the text of a post's preview where a language has none yet, then renders again the translated copies that differ from the original with its current translation. Core renders the original and its translated copies in separate jobs, in no fixed order, so a copy can be stored before the original is complete.
  class RssOneboxRefreshTranslations < ::Jobs::Base
    def execute(args)
      return unless SiteSetting.content_localization_enabled
      wait = ::DiscourseRssOnebox::Renderer.refresh_wait(args[:post_id])
      return Jobs.enqueue_in(wait.seconds, :rss_onebox_refresh_translations, post_id: args[:post_id]) if wait > 0

      # One job per post at a time: a second one could otherwise start during the first one's requests and make them again.
      DistributedMutex.synchronize("rss_onebox_translations_#{args[:post_id]}", validity: 10.minutes) do
        post = Post.find_by(id: args[:post_id])
        next unless post&.topic && ::DiscourseRssOnebox::Renderer.handles?(post)
        ::DiscourseRssOnebox::Translator.translate!(post)
        ::DiscourseRssOnebox::Renderer.refresh_translations(post)
      end
    end
  end
end
