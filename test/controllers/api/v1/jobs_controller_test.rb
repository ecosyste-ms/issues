require 'test_helper'

class Api::V1::JobsControllerTest < ActionDispatch::IntegrationTest
  test 'job posts reuse pending lookups until completion' do
    repo = create(:repository, :old_sync)
    SyncIssuesWorker.expects(:perform_async).twice.returns('first', 'second')
    get api_v1_repositories_lookup_path, params: { url: repo.html_url }
    job = Job.find_by!(url: repo.html_url)
    assert_no_difference 'Job.count' do
      post api_v1_jobs_path, params: { url: repo.html_url.upcase + '/' }, as: :json
      assert_redirected_to api_v1_job_path(job)
    end

    job.update!(status: 'complete')
    assert_difference 'Job.count', 1 do
      post api_v1_jobs_path, params: { url: repo.html_url }, as: :json
    end
    assert_redirected_to api_v1_job_path(Job.find_by!(sidekiq_id: 'second'))
  end

  test 'create job with valid url' do
    url = 'https://github.com/rails/rails'
    
    # Mock the async job
    SyncIssuesWorker.expects(:perform_async).once.returns('test-jid')
    
    assert_difference 'Job.count', 1 do
      post api_v1_jobs_path, params: { url: url }, as: :json
    end
    
    job = Job.last
    assert_equal url, job.url
    assert_equal 'pending', job.status
    assert_redirected_to api_v1_job_path(job)
  end

  test 'create job returns error for missing url' do
    post api_v1_jobs_path, params: {}, as: :json
    assert_response :bad_request
    
    json = JSON.parse(response.body)
    assert_equal 'Bad Request', json['title']
    assert json['details'].is_a?(Array)
  end

  test 'create job returns error for invalid url' do
    post api_v1_jobs_path, params: { url: '' }, as: :json
    assert_response :bad_request
    
    json = JSON.parse(response.body)
    assert_equal 'Bad Request', json['title']
  end

  test 'create job records IP address' do
    url = 'https://github.com/rails/rails'
    SyncIssuesWorker.expects(:perform_async).once.returns('test-jid')
    
    post api_v1_jobs_path, params: { url: url }, as: :json, headers: { 'REMOTE_ADDR' => '1.2.3.4' }
    
    job = Job.last
    assert_equal '1.2.3.4', job.ip
  end

  test 'show returns job details' do
    job = create(:job, url: 'https://github.com/rails/rails', status: 'pending')
    
    # Mock check_status
    Job.any_instance.expects(:check_status).once
    
    get api_v1_job_path(job), as: :json
    assert_response :success
    
    json = JSON.parse(response.body)
    assert_equal job.id, json['id']
    assert_equal job.url, json['url']
    assert_equal job.status, json['status']
  end

  test 'show raises not found for non-existent job' do
    get api_v1_job_path('nonexistent'), as: :json
    assert_response :not_found
  end

  test 'show calls check_status to update job' do
    job = create(:job, url: 'https://github.com/rails/rails', status: 'queued', sidekiq_id: 'fake-id')
    
    # Mock the status check
    Job.any_instance.expects(:fetch_status).returns('complete')
    
    get api_v1_job_path(job), as: :json
    assert_response :success
    
    job.reload
    assert_equal 'complete', job.status
  end
end
