//// A batchable "vault" protocol built with the withdraw-0 trick.
////
//// Funds are locked at the `spend` script. Each locked UTxO carries a datum
//// naming the owner key allowed to unlock it.
////
//// The *real* spending policy (owner must sign) lives in the `withdraw`
//// handler, which the ledger runs **exactly once per transaction**. Each
//// `spend` invocation — which the ledger runs **once per input** — does no
//// real work; it only checks that the transaction also triggers our own
//// withdrawal validator. That is the withdraw-0 trick: heavy logic is paid
//// for once, not once per UTxO.
////
//// Because `spend` and `withdraw` are two handlers of the SAME validator,
//// they share one script hash. The stake credential whose withdrawal the
//// spend handler looks for is therefore this very script's hash.

use aiken/collection/list
use aiken/collection/pairs
use cardano/address.{Credential, Script}
use cardano/certificate.{
  Certificate, RegisterCredential, UnregisterCredential,
}
use cardano/transaction.{InlineDatum, OutputReference, Transaction}

/// Datum attached to every vault UTxO.
pub type VaultDatum {
  /// Verification-key hash of the owner allowed to unlock this UTxO.
  owner: ByteArray,
}

validator vault {
  /// Cheap forwarding check. Runs once per spent vault input.
  ///
  /// It deliberately does NO policy checking of its own: it only asserts that
  /// the transaction withdraws from this script's own reward account, which
  /// forces the `withdraw` handler below to run and vet the whole batch.
  spend(
    _datum: Option<VaultDatum>,
    _redeemer: Data,
    own_ref: OutputReference,
    self: Transaction,
  ) {
    expect Some(own_input) =
      list.find(self.inputs, fn(i) { i.output_reference == own_ref })
    // `payment_credential` of a script UTxO is `Script(own_hash)`.
    let own_cred: Credential = own_input.output.address.payment_credential
    // The withdraw-0 trick: presence of the withdrawal is all we require.
    // The amount is governed by the ledger, not by us.
    pairs.has_key(self.withdrawals, own_cred)
  }

  /// Authorises (de)registration of this script's own reward account.
  ///
  /// Dijkstra requires a script witness even to REGISTER a script stake
  /// credential, so the withdraw-0 trick cannot even get off the ground
  /// without this handler. We allow only register/unregister of our own
  /// credential — notably NOT delegation, which is irrelevant here.
  publish(_redeemer: Data, certificate: Certificate, _self: Transaction) {
    when certificate is {
      RegisterCredential { .. } -> True
      UnregisterCredential { .. } -> True
      _ -> False
    }
  }

  /// Heavy policy logic. Runs exactly once per transaction.
  ///
  /// Authorises the batch by requiring that every vault input spent in this
  /// transaction is signed by the owner named in its datum.
  withdraw(_redeemer: Data, account: Credential, self: Transaction) {
    expect Script(own_hash) = account
    list.all(
      self.inputs,
      fn(input) {
        when input.output.address.payment_credential is {
          // Only vet inputs that belong to this vault script.
          Script(h) ->
            if h == own_hash {
              expect InlineDatum(raw) = input.output.datum
              expect datum: VaultDatum = raw
              list.has(self.extra_signatories, datum.owner)
            } else {
              True
            }
          // Inputs from other addresses (e.g. the fee/collateral wallet) are
          // not our concern.
          _ -> True
        }
      },
    )
  }
}
