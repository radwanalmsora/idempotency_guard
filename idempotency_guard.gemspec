# frozen_string_literal: true

require_relative "lib/idempotency_guard/version"

Gem::Specification.new do |spec|
  spec.name          = "idempotency_guard"
  spec.version       = IdempotencyGuard::VERSION
  spec.authors       = ["Radwan Almsora"]
  spec.email         = ["retwan.tech@gmail.com"]

  spec.summary       = "Stripe-style Idempotency-Key middleware for Rack. Safe retries, no duplicate charges."
  spec.description   = "Rack middleware that makes POST and PATCH requests safe to retry using an Idempotency-Key " \
                       "header. Replays the saved response for retries, answers 409 while the first request is " \
                       "still running, answers 422 when a key is reused for a different request, and isolates " \
                       "keys per client. Pluggable stores (memory, or any Rails.cache compatible cache). " \
                       "Pure Ruby, zero dependencies."
  spec.homepage      = "https://github.com/radwanalmsora/idempotency_guard"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 2.7.0"

  spec.metadata["homepage_uri"]          = spec.homepage
  spec.metadata["source_code_uri"]       = spec.homepage
  spec.metadata["changelog_uri"]         = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"]       = "#{spec.homepage}/issues"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir["lib/**/*.rb", "README.md", "LICENSE.txt", "CHANGELOG.md"]
  spec.require_paths = ["lib"]
end
