# frozen_string_literal: true

module Jobs
  # Renders a post's translated copies again when they differ from the original. Core renders the original and its translated copies in separate jobs, in no fixed order, so a copy can be stored before the original is complete.
  class RssOneboxRefreshTranslations < ::Jobs::Base
    def execute(args)
      return unless SiteSetting.content_localization_enabled
      post = Post.find_by(id: args[:post_id])
      ::DiscourseRssOnebox::Renderer.refresh_translations(post) if post
    end
  end
end
