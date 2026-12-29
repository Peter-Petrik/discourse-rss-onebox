# frozen_string_literal: true

module ::DiscourseRssOnebox
  SUMMARY_FIELD = "rss_onebox_summary"
  VIDEO_FIELD = "rss_onebox_video_description"

  # Adds stored feed data to a post's rendered HTML during core's post processing, after oneboxes are built and before the HTML is saved. The post's raw body is never changed. Core renders each translated copy of a post separately, from its own copy of the link, so translated copies are handled by apply_to_translation.
  module Renderer
    URL_PATTERN = %r{https?://[^\s<>"]+}
    # Everything core can build from a bare link: cards, lazy players, and embedded or plain media.
    PREVIEW_SELECTOR = ".onebox:not(a), .lazy-video-container, iframe, video, audio"

    def self.apply(doc, post)
      add_feed_data(doc, post) if handles?(post)
    end

    # A translated copy that is only the link shows what the original shows. Core builds the copy's preview with a fetch of its own, which can fail or return something else, and keeps the result until the next rebake. The copy's own preview is used only while the original has none.
    def self.apply_to_translation(doc, post, localization)
      return unless handles?(post) && link_only?(post, localization)
      # Read from the database because the post object can predate the original's post processing: a new import is translated within seconds.
      original = with_feed_data(Post.where(id: post.id).pick(:cooked), post)
      if follows_original?(original, doc)
        doc.children = original.children
      else
        add_feed_data(doc, post)
      end
      translate_preview(doc, post, localization.locale)
    end

    # Replaces the heading and the text with their translations where there are any. A player keeps its own title, which belongs to the video.
    def self.translate_preview(doc, post, locale)
      if (heading = Translator.heading(post, locale)) && (node = heading_node(doc))
        node.content = heading
      end

      text = Translator.stored(post, locale)
      return if text.nil?
      if (description = doc.at_css(".rss-onebox-description"))
        description.replace(video_html(text))
      elsif (node = text_node(doc))
        node.content = text.squish
      end
    end

    def self.heading_node(doc)
      doc.at_css("aside.onebox article.onebox-body h3 a") || doc.at_css("aside.onebox article.onebox-body h3")
    end

    # The preview's description: the first paragraph with text in the preview, or the summary below a bare link.
    def self.text_node(doc)
      doc.css("aside.onebox article.onebox-body > p, .rss-onebox-summary").find { |p| p.text.strip.present? }
    end

    # True when both the original and the copy are nothing but the article's link. False for a translation written by hand, such as text around the link, a named link, or a link to a translated article. Those are never changed.
    def self.link_only?(post, localization)
      embed_url = post.topic.topic_embed.embed_url
      [post.raw, localization.raw].all? { |raw| ::DiscourseRssOnebox.onebox_body?(raw, embed_url) }
    end

    # A post's stored HTML with the feed data, which is not in it yet between a rebake and the end of post processing.
    def self.with_feed_data(html, post)
      Nokogiri::HTML5.fragment(html.to_s).tap { |doc| add_feed_data(doc, post) }
    end

    def self.follows_original?(original, copy)
      original.at_css(PREVIEW_SELECTOR).present? || copy.at_css(PREVIEW_SELECTOR).nil?
    end

    def self.handles?(post)
      return false unless post.is_first_post?
      topic = post.topic
      topic.present? && ::DiscourseRssOnebox.configured?(topic.category_id) && topic.topic_embed.present?
    end

    def self.add_feed_data(doc, post)
      return if doc.at_css(".rss-onebox-description, .rss-onebox-summary")

      video = post.custom_fields[VIDEO_FIELD]
      summary = post.custom_fields[SUMMARY_FIELD]
      player = doc.at_css(".lazy-video-container")

      if player
        if SiteSetting.rss_onebox_youtube_descriptions && video.present?
          player.add_next_sibling(video_html(video))
        end
        return
      end

      return unless SiteSetting.rss_onebox_enhanced && summary.present?

      if (box = doc.at_css("aside.onebox article.onebox-body"))
        return if box.css("> p").any? { |p| p.text.strip.present? }
        paragraph = "<p>#{ERB::Util.html_escape(summary)}</p>"
        (h3 = box.at_css("h3")) ? h3.add_next_sibling(paragraph) : box.add_child(paragraph)
      elsif !doc.at_css("aside.onebox")
        doc.add_child(%(<p class="rss-onebox-summary">#{ERB::Util.html_escape(summary)}</p>))
      end
    end

    # The translated copies of a post that differ from the original with its current translation.
    def self.incomplete_translations(post)
      return [] unless handles?(post)
      post.localizations.select do |localization|
        next false unless link_only?(post, localization)
        copy = Nokogiri::HTML5.fragment(localization.cooked.to_s)
        original = with_feed_data(post.cooked, post)
        expected = follows_original?(original, copy) ? original : with_feed_data(localization.cooked, post)
        translate_preview(expected, post, localization.locale)
        visible_content(expected) != visible_content(copy)
      end
    end

    # What a reader sees. Attributes are left out except media sources, because other plugins add their own to one copy and not to another.
    def self.visible_content(doc)
      [doc.text.squish, doc.css("img, iframe, video, audio, source").map { |node| node["src"] }]
    end

    # How long nothing may have happened to a post before its copies are compared. Core and Discourse AI save the HTML of an original or a copy a few seconds after the event that queues the comparison.
    QUIET_PERIOD = 1.minute

    # Queues the job that brings a post's translated copies up to date. While one is queued, later events only record their time, so the several events of one import, or an event for a post the enhance task has already queued, do not add jobs.
    def self.queue_refresh(post, delay = QUIET_PERIOD)
      return if !SiteSetting.content_localization_enabled || post.nil? || !handles?(post)
      key = refresh_key(post.id)
      now = Time.now.to_i
      return if Discourse.redis.set(key, now, xx: true, keepttl: true)
      Discourse.redis.set(key, now, ex: (delay + 10.minutes).to_i)
      Jobs.enqueue_in(delay, :rss_onebox_refresh_translations, post_id: post.id)
    end

    # Called when the job starts. Returns the seconds still missing from the quiet period, or 0 when the job can run, in which case the next event queues a new one.
    def self.refresh_wait(post_id)
      last_event = Discourse.redis.get(refresh_key(post_id)).to_i
      wait = last_event + QUIET_PERIOD.to_i - Time.now.to_i
      return wait if wait > 0
      Discourse.redis.del(refresh_key(post_id))
      0
    end

    def self.refresh_key(post_id)
      "rss_onebox_refresh_#{post_id}"
    end

    # Queues core's own job for each incomplete translated copy. With recook, the job starts from the copy's stored text, so nothing is translated again. Returns the number queued.
    def self.refresh_translations(post)
      incomplete_translations(post).each do |localization|
        Jobs.enqueue(:process_localized_cooked, post_localization_id: localization.id, recook: true)
      end.size
    end

    # The full description: blank lines separate paragraphs, single newlines become line breaks, and URLs become links.
    def self.video_html(text)
      paragraphs =
        text
          .strip
          .split(/\n\s*\n/)
          .map { |block| "<p>#{block.strip.split("\n").map { |line| linkify(line) }.join("<br>")}</p>" }
      %(<div class="rss-onebox-description">#{paragraphs.join}</div>)
    end

    def self.linkify(line)
      out = +""
      last = 0
      line.to_enum(:scan, URL_PATTERN).each do
        m = Regexp.last_match
        out << ERB::Util.html_escape(line[last...m.begin(0)])
        url = ERB::Util.html_escape(m[0])
        out << %(<a href="#{url}" rel="nofollow ugc noopener" target="_blank">#{url}</a>)
        last = m.end(0)
      end
      out << ERB::Util.html_escape(line[last..])
    end

    # True when the rendered first post would benefit from a stored summary: a onebox without a description, or a bare link where the onebox failed.
    def self.needs_summary?(cooked)
      doc = Nokogiri::HTML5.fragment(cooked.to_s)
      return false if doc.at_css(".lazy-video-container")
      box = doc.at_css("aside.onebox article.onebox-body")
      return box.css("> p").none? { |p| p.text.strip.present? } if box
      !doc.at_css("aside.onebox")
    end
  end
end
