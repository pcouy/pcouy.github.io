# frozen_string_literal: true

# Jekyll plugin + standalone updater for Lemmy comment trees.
#
#   bundle exec ruby _plugins/lemmy_comments.rb [--no-commit] [--source DIR]
#
# Config (_config.yml):   lemmy_instance: lemmy.world
# Post front matter:      lemmy_post_id: 12345        (or a list of IDs)
# Output:                 _data/comments/<post file name>.json
# Liquid:                 page.lemmy_comments (array of root comment nodes)

return if defined?(Jekyll::LemmyComments) # Jekyll re-requires this file when run as a script

require 'jekyll'
require 'json'
require 'net/http'
require 'open3'
require 'optparse'
require 'fileutils'

module Jekyll
  module LemmyComments
    class Error < StandardError; end

    PAGE_LIMIT = 50
    MAX_PAGES = 200
    MAX_DEPTH = 8
    COMMIT_MESSAGE = 'Update comments'

    # Same sanitizing as Jekyll's DataReader, so file names and data keys match.
    def self.data_key(post)
      post.basename_without_ext.gsub(/[^\w\s-]+/, '').gsub(/\s+/, '_')
    end

    # Talks to the Lemmy API
    class Client
      def initialize(instance)
        base = instance.to_s.strip.chomp('/')
        base = "https://#{base}" unless base.match?(%r{\Ahttps?://})
        @base = base
      end

      # Flat list of (slimmed) comment views for one Lemmy post, all pages.
      def comments_for(post_id)
        seen = {}
        (1..MAX_PAGES).each do |page|
          views = get_json(post_id, page)['comments'] || []
          fresh = views.reject { |cv| seen.key?(cv['comment']['id']) }
          break if fresh.empty?

          fresh.each { |cv| seen[cv['comment']['id']] = slim(cv) }
        end
        seen.values
      end

      private

      def get_json(post_id, page)
        query = URI.encode_www_form(
          post_id: post_id, sort: 'Top', max_depth: MAX_DEPTH, limit: PAGE_LIMIT, page: page
        )
        JSON.parse(get("#{@base}/api/v3/comment/list?#{query}"))
      end

      def get(url, tries = 5, redirects = 5)
        uri = URI.parse(url)
        req = Net::HTTP::Get.new(uri, 'User-Agent' => 'jekyll-lemmy-comments', 'Accept' => 'application/json')
        res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') { |http| http.request(req) }
        case res
        when Net::HTTPSuccess then res.body.dup.force_encoding('UTF-8')
        when Net::HTTPRedirection
          raise Error, "Too many redirects for #{url}" if redirects.zero?

          get(URI.join(url, res['location']).to_s, tries, redirects - 1)
        else raise Error, "HTTP #{res.code} for #{url}"
        end
      rescue Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError, Net::OpenTimeout, Net::ReadTimeout
        tries -= 1
        raise if tries.zero?

        Jekyll.logger.warn 'Lemmy:', "Connection problem for #{url}, retrying in 2s (#{tries} left)"
        sleep 2
        retry
      end

      # Keep only what templates need, to keep the committed JSON small
      def slim(cv)
        {
          'comment' => cv['comment'].slice('id', 'content', 'path', 'published', 'updated',
                                           'ap_id', 'deleted', 'removed'),
          'creator' => cv['creator'].slice('id', 'name', 'display_name', 'actor_id', 'avatar'),
          'counts'  => cv['counts'].slice('upvotes', 'downvotes', 'score', 'child_count')
        }
      end
    end

    # Turns a flat comment list into a tree sorted by cumulative upvotes
    module Tree
      module_function

      def build(views)
        nodes = views.to_h { |cv| [cv['comment']['id'], cv.merge('replies' => [])] }
        roots = []
        nodes.each_value do |node|
          ids = node['comment']['path'].split('.').map(&:to_i)
          parent = ids.length > 2 ? nodes[ids[-2]] : nil
          (parent ? parent['replies'] : roots) << node
        end
        roots.each { |root| annotate(root) }
        sort(roots)
      end

      def annotate(node)
        node['replies'].each { |child| annotate(child) }
        node['replies'] = sort(node['replies'])
        node['cumulative_upvotes'] =
          node['counts']['upvotes'].to_i + node['replies'].sum { |c| c['cumulative_upvotes'] }
      end

      def sort(nodes)
        nodes.sort_by { |n| [-(n['cumulative_upvotes'] || 0), n['comment']['id']] }
      end
      #
      # Total number of comments in a tree, replies included
      def count(nodes)
        nodes.sum { |n| 1 + count(n['replies']) }
      end
    end

    # Fetches comments for every post and commits the changes
    class Updater
      def initialize(site, commit: true)
        @site = site
        @commit = commit
      end

      def run
        instance = @site.config['lemmy_instance']
        raise Error, 'lemmy_instance is not set in _config.yml' if instance.to_s.strip.empty?

        client = Client.new(instance)
        FileUtils.mkdir_p(data_dir)

        @site.posts.docs.each do |post|
          ids = Array(post.data['lemmy_post_id']).map(&:to_s).reject(&:empty?)
          next if ids.empty?

          update_post(client, post, ids)
        end

        commit_changes if @commit
      end

      private

      def data_dir
        File.join(@site.source, @site.config['data_dir'] || '_data', 'comments')
      end

      def update_post(client, post, ids)
        name = LemmyComments.data_key(post)
        Jekyll.logger.info 'Lemmy:', "#{name} (lemmy post #{ids.join(', ')})"
        views = ids.flat_map { |id| client.comments_for(id) }
        json = "#{JSON.pretty_generate(Tree.build(views))}\n"
        path = File.join(data_dir, "#{name}.json")
        File.write(path, json) unless File.exist?(path) && File.read(path) == json
      rescue Error, JSON::ParserError, SystemCallError => e
        Jekyll.logger.warn 'Lemmy:', "Skipping #{name}: #{e.message} (keeping existing file)"
      end

      def commit_changes
        rel = data_dir.delete_prefix("#{@site.source}/")
        git('rev-parse', '--is-inside-work-tree') or raise Error, 'Not inside a git repository'
        git('add', '--all', '--', rel) or raise Error, 'git add failed'
        if git('diff', '--cached', '--quiet', '--', rel)
          Jekyll.logger.info 'Lemmy:', 'No changes to commit'
        else
          git('commit', '-m', COMMIT_MESSAGE, '--', rel) or raise Error, 'git commit failed'
          Jekyll.logger.info 'Lemmy:', "Committed: #{COMMIT_MESSAGE}"
        end
      end

      def git(*args)
        out, status = Open3.capture2e('git', *args, chdir: @site.source)
        Jekyll.logger.debug 'git:', out unless out.empty?
        status.success?
      end
    end

    def self.run_cli(argv)
      opts = { commit: true }
      OptionParser.new do |o|
        o.banner = 'Usage: ruby _plugins/lemmy_comments.rb [options]'
        o.on('--no-commit', "Don't commit the result") { opts[:commit] = false }
        o.on('-s', '--source DIR', 'Site source directory') { |d| opts[:source] = d }
      end.parse!(argv)

      config = Jekyll.configuration(opts[:source] ? { 'source' => opts[:source] } : {})
      site = Jekyll::Site.new(config)
      site.reset
      site.read
      Updater.new(site, commit: opts[:commit]).run
    rescue Error => e
      Jekyll.logger.error 'Lemmy:', e.message
      exit 1
    end
  end
end

# Expose the data as `lemmy_comments` and `lemmy_comment_count` on every post
Jekyll::Hooks.register :site, :post_read do |site|
  site.posts.docs.each do |post|
    tree = site.data.dig('comments', Jekyll::LemmyComments.data_key(post)) || []
    post.data['lemmy_comments'] = tree
    post.data['lemmy_comment_count'] = Jekyll::LemmyComments::Tree.count(tree)
  end
end

Jekyll::LemmyComments.run_cli(ARGV) if $PROGRAM_NAME == __FILE__
