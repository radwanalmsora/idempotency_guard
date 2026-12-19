# Changelog

## 1.0.0
- Initial release.
- `IdempotencyGuard::Middleware`: replay, 409 for in-flight requests, 422 for key reuse, per-client scoping.
- Stores: `Stores::Memory` and `Stores::CacheStore` (Rails.cache compatible).
