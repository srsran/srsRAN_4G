// SPDX-FileCopyrightText: Copyright (C) 2013-2026 Software Radio Systems Limited
// SPDX-License-Identifier: AGPL-3.0-or-later

#include "pdcp_lte_test.h"
#include <numeric>

/*
 * Genric function to test reception of in-sequence packets
 */
int test_rx(std::vector<pdcp_test_event_t>      events,
            const srsran::pdcp_lte_state_t&     init_state,
            uint8_t                             pdcp_sn_len,
            srsran::pdcp_rb_type_t              rb_type,
            uint32_t                            n_sdus_exp,
            const srsran::unique_byte_buffer_t& sdu_exp,
            srslog::basic_logger&               logger)

{
  srsran::pdcp_config_t cfg_rx = {1,
                                  rb_type,
                                  srsran::SECURITY_DIRECTION_DOWNLINK,
                                  srsran::SECURITY_DIRECTION_UPLINK,
                                  pdcp_sn_len,
                                  srsran::pdcp_t_reordering_t::ms500,
                                  srsran::pdcp_discard_timer_t::infinity,
                                  false,
                                  srsran::srsran_rat_t::lte};

  pdcp_lte_test_helper     pdcp_hlp_rx(cfg_rx, sec_cfg, logger);
  srsran::pdcp_entity_lte* pdcp_rx = &pdcp_hlp_rx.pdcp;
  gw_dummy*                gw_rx   = &pdcp_hlp_rx.gw;
  rrc_dummy*               rrc_rx  = &pdcp_hlp_rx.rrc;
  srsue::stack_test_dummy* stack   = &pdcp_hlp_rx.stack;
  pdcp_hlp_rx.set_pdcp_initial_state(init_state);

  // Generate test message and encript/decript SDU.
  for (pdcp_test_event_t& event : events) {
    // Decript and integrity check the PDU
    pdcp_rx->write_pdu(std::move(event.pkt));
    for (uint32_t i = 0; i < event.ticks; ++i) {
      stack->run_tti();
    }
  }

  // Test if the number of RX packets
  if (rb_type == srsran::PDCP_RB_IS_DRB) {
    TESTASSERT(gw_rx->rx_count == n_sdus_exp);
    if (n_sdus_exp > 0) {
      srsran::unique_byte_buffer_t sdu_act = srsran::make_byte_buffer();
      gw_rx->get_last_pdu(sdu_act);
      TESTASSERT(compare_two_packets(sdu_exp, sdu_act) == 0);
    }

  } else {
    TESTASSERT(rrc_rx->rx_count == n_sdus_exp);
    if (n_sdus_exp > 0) {
      srsran::unique_byte_buffer_t sdu_act = srsran::make_byte_buffer();
      rrc_rx->get_last_pdu(sdu_act);
      TESTASSERT(compare_two_packets(sdu_exp, sdu_act) == 0);
    }
  }
  return 0;
}

/*
 * RX Test: PDCP Entity with SN LEN = 5 and 12.
 * PDCP entity configured with EIA2 and EEA2
 */
int test_rx_all(srslog::basic_logger& logger)
{
  // Test SDUs
  srsran::unique_byte_buffer_t tst_sdu1 = srsran::make_byte_buffer(); // SDU 1
  tst_sdu1->append_bytes(sdu1, sizeof(sdu1));
  srsran::unique_byte_buffer_t tst_sdu2 = srsran::make_byte_buffer(); // SDU 2
  tst_sdu2->append_bytes(sdu2, sizeof(sdu2));

  /*
   * RX Test 1: PDCP LTE Entity with SN LEN = 5
   * Test in-sequence reception of 32 packets.
   * This tests correct handling of HFN in the case of SN wraparound (SN LEN 5)
   */
  {
    std::vector<uint32_t> test1_counts(2);                   // Test two packets
    std::iota(test1_counts.begin(), test1_counts.end(), 31); // Starting at COUNT 31
    std::vector<pdcp_test_event_t> test1_pdus = gen_expected_pdus_vector(
        tst_sdu1, test1_counts, srsran::PDCP_SN_LEN_5, srsran::PDCP_RB_IS_SRB, sec_cfg, logger);
    srsran::pdcp_lte_state_t test1_init_state = {
        .next_pdcp_tx_sn = 0, .tx_hfn = 0, .rx_hfn = 0, .next_pdcp_rx_sn = 31, .last_submitted_pdcp_rx_sn = 30};
    TESTASSERT(test_rx(std::move(test1_pdus),
                       test1_init_state,
                       srsran::PDCP_SN_LEN_5,
                       srsran::PDCP_RB_IS_SRB,
                       2,
                       tst_sdu1,
                       logger) == 0);
  }

  /*
   * RX Test 2: PDCP LTE Entity with SN LEN = 12
   * Test in-sequence reception of 4096 packets.
   * This tests correct handling of HFN in the case of SN wraparound (SN LEN 12)
   */
  {
    std::vector<uint32_t> test_counts(2);                    // Test two packets
    std::iota(test_counts.begin(), test_counts.end(), 4095); // Starting at COUNT 4095
    std::vector<pdcp_test_event_t> test_pdus = gen_expected_pdus_vector(
        tst_sdu1, test_counts, srsran::PDCP_SN_LEN_12, srsran::PDCP_RB_IS_DRB, sec_cfg, logger);
    srsran::pdcp_lte_state_t test_init_state = {
        .next_pdcp_tx_sn = 0, .tx_hfn = 0, .rx_hfn = 0, .next_pdcp_rx_sn = 4095, .last_submitted_pdcp_rx_sn = 4094};
    TESTASSERT(test_rx(std::move(test_pdus),
                       test_init_state,
                       srsran::PDCP_SN_LEN_12,
                       srsran::PDCP_RB_IS_DRB,
                       2,
                       tst_sdu1,
                       logger) == 0);
  }

  /*
   * RX Test 3: PDCP LTE Entity with SN LEN = 12
   * Test reception of a dublicate SN, the duplicate should just be dropped.
   */
  {
    std::vector<uint32_t> test_counts(2);                  // Test two packets
    std::iota(test_counts.begin(), test_counts.end(), 31); // Starting at COUNT 31
    std::vector<pdcp_test_event_t> test_pdus = gen_expected_pdus_vector(
        tst_sdu1, test_counts, srsran::PDCP_SN_LEN_12, srsran::PDCP_RB_IS_DRB, sec_cfg, logger);
    srsran::pdcp_lte_state_t test_init_state = {
        .next_pdcp_tx_sn = 0, .tx_hfn = 0, .rx_hfn = 0, .next_pdcp_rx_sn = 32, .last_submitted_pdcp_rx_sn = 31};
    TESTASSERT(test_rx(std::move(test_pdus),
                       test_init_state,
                       srsran::PDCP_SN_LEN_12,
                       srsran::PDCP_RB_IS_DRB,
                       test_counts.size() - 1,
                       tst_sdu1,
                       logger) == 0);
  }

  return SRSRAN_SUCCESS;
}

// Basic test to verify the correct handling of PDCP status PDUs on DRBs
// As long as we don't implement status reporting, the PDU shall be dropped
int test_rx_control_pdu(srslog::basic_logger& logger)
{
  const uint8_t pdcp_status_report_long[] = {0x0a, 0xc9, 0x3c};

  std::vector<pdcp_test_event_t> pdu_vec;

  pdcp_test_event_t event;
  event.pkt = srsran::make_byte_buffer();
  memcpy(event.pkt->msg, pdcp_status_report_long, sizeof(pdcp_status_report_long));
  event.pkt->N_bytes = sizeof(pdcp_status_report_long);
  pdu_vec.push_back(std::move(event));

  srsran::unique_byte_buffer_t tst_sdu1 = srsran::make_byte_buffer();

  srsran::pdcp_lte_state_t test_init_state = {
      .next_pdcp_tx_sn = 0, .tx_hfn = 0, .rx_hfn = 0, .next_pdcp_rx_sn = 32, .last_submitted_pdcp_rx_sn = 31};
  TESTASSERT(
      test_rx(
          std::move(pdu_vec), test_init_state, srsran::PDCP_SN_LEN_12, srsran::PDCP_RB_IS_DRB, 0, tst_sdu1, logger) ==
      0);

  return SRSRAN_SUCCESS;
}

/*
 * RX Test: SRB entity with integrity and encryption in both directions.
 * Enabling only the TX direction keeps the RX integrity check and the RX deciphering.
 */
int test_rx_security_stays_enabled(srslog::basic_logger& logger)
{
  srsran::unique_byte_buffer_t tst_sdu1 = srsran::make_byte_buffer();
  tst_sdu1->append_bytes(sdu1, sizeof(sdu1));

  std::vector<pdcp_test_event_t> pdus =
      gen_expected_pdus_vector(tst_sdu1, {0, 1}, srsran::PDCP_SN_LEN_5, srsran::PDCP_RB_IS_SRB, sec_cfg, logger);
  // Corrupt the MAC-I of the second PDU.
  pdus[1].pkt->msg[pdus[1].pkt->N_bytes - 1] ^= 0xff;

  srsran::pdcp_config_t    cfg_rx = {1,
                                     srsran::PDCP_RB_IS_SRB,
                                     srsran::SECURITY_DIRECTION_DOWNLINK,
                                     srsran::SECURITY_DIRECTION_UPLINK,
                                     srsran::PDCP_SN_LEN_5,
                                     srsran::pdcp_t_reordering_t::ms500,
                                     srsran::pdcp_discard_timer_t::infinity,
                                     false,
                                     srsran::srsran_rat_t::lte};
  pdcp_lte_test_helper     pdcp_hlp_rx(cfg_rx, sec_cfg, logger);
  srsran::pdcp_entity_lte* pdcp_rx = &pdcp_hlp_rx.pdcp;
  rrc_dummy*               rrc_rx  = &pdcp_hlp_rx.rrc;
  pdcp_rx->enable_integrity(srsran::DIRECTION_TX);
  pdcp_rx->enable_encryption(srsran::DIRECTION_TX);

  // The entity deciphers the PDU with a valid MAC-I and delivers it.
  pdcp_rx->write_pdu(std::move(pdus[0].pkt));
  TESTASSERT(rrc_rx->rx_count == 1);
  TESTASSERT(compare_two_packets(tst_sdu1, rrc_rx->last_pdu) == 0);

  // The entity drops the PDU with an invalid MAC-I.
  pdcp_rx->write_pdu(std::move(pdus[1].pkt));
  TESTASSERT(rrc_rx->rx_count == 1);

  return SRSRAN_SUCCESS;
}

/*
 * RX Test: SRB entity in RX integrity report mode, with integrity in the TX direction only.
 * The entity delivers every PDU and marks a valid MAC-I in the PDU metadata.
 */
int test_rx_integrity_report(srslog::basic_logger& logger)
{
  srsran::unique_byte_buffer_t tst_sdu1 = srsran::make_byte_buffer();
  tst_sdu1->append_bytes(sdu1, sizeof(sdu1));

  // The UE sends the PDUs with integrity protection and without ciphering.
  srsran::as_security_config_t sec_cfg_no_cipher = sec_cfg;
  sec_cfg_no_cipher.cipher_algo                  = srsran::CIPHERING_ALGORITHM_ID_EEA0;
  std::vector<pdcp_test_event_t> pdus            = gen_expected_pdus_vector(
      tst_sdu1, {0, 1}, srsran::PDCP_SN_LEN_5, srsran::PDCP_RB_IS_SRB, sec_cfg_no_cipher, logger);
  // Corrupt the MAC-I of the second PDU.
  pdus[1].pkt->msg[pdus[1].pkt->N_bytes - 1] ^= 0xff;

  srsran::pdcp_config_t   cfg_rx = {1,
                                    srsran::PDCP_RB_IS_SRB,
                                    srsran::SECURITY_DIRECTION_DOWNLINK,
                                    srsran::SECURITY_DIRECTION_UPLINK,
                                    srsran::PDCP_SN_LEN_5,
                                    srsran::pdcp_t_reordering_t::ms500,
                                    srsran::pdcp_discard_timer_t::infinity,
                                    false,
                                    srsran::srsran_rat_t::lte};
  rlc_dummy               rlc(logger);
  rrc_dummy               rrc(logger);
  gw_dummy                gw(logger);
  srsue::stack_test_dummy stack;
  srsran::pdcp_entity_lte pdcp_rx(&rlc, &rrc, &gw, &stack.task_sched, logger, 0);
  pdcp_rx.configure(cfg_rx);
  pdcp_rx.config_security(sec_cfg_no_cipher);
  pdcp_rx.enable_integrity(srsran::DIRECTION_TX);
  pdcp_rx.enable_rx_integrity_report();

  // The entity delivers the PDU with a valid MAC-I and marks it as verified.
  pdcp_rx.write_pdu(std::move(pdus[0].pkt));
  TESTASSERT(rrc.rx_count == 1);
  TESTASSERT(rrc.last_pdu->md.integrity_verified);
  TESTASSERT(compare_two_packets(tst_sdu1, rrc.last_pdu) == 0);

  // The entity delivers the PDU with an invalid MAC-I and marks it as not verified.
  pdcp_rx.write_pdu(std::move(pdus[1].pkt));
  TESTASSERT(rrc.rx_count == 2);
  TESTASSERT(not rrc.last_pdu->md.integrity_verified);
  TESTASSERT(compare_two_packets(tst_sdu1, rrc.last_pdu) == 0);

  return SRSRAN_SUCCESS;
}

// Setup all tests
int run_all_tests()
{
  // Setup log
  auto& logger = srslog::fetch_basic_logger("PDCP LTE Test RX", false);
  logger.set_level(srslog::basic_levels::debug);
  logger.set_hex_dump_max_size(128);

  TESTASSERT(test_rx_all(logger) == 0);
  TESTASSERT(test_rx_control_pdu(logger) == 0);
  TESTASSERT(test_rx_security_stays_enabled(logger) == 0);
  TESTASSERT(test_rx_integrity_report(logger) == 0);

  return 0;
}

int main()
{
  srslog::init();

  if (run_all_tests() != SRSRAN_SUCCESS) {
    fprintf(stderr, "pdcp_nr_tests_rx() failed\n");
    return SRSRAN_ERROR;
  }

  return SRSRAN_SUCCESS;
}
